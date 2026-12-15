import DesignSystem
import Domain
import SwiftUI

@MainActor
@Observable
final class AccountsViewModel {
    /// До первого ответа пустой список не означает, что счёт удалён.
    enum AccountState { case loading, ready, failed }

    private(set) var accounts: [Account] = []
    /// При ошибке и до первого ответа повторной подписки редактор не может сохранить счёт.
    private(set) var accountState = AccountState.loading
    /// Изменение номера перезапускает только подписку на счета.
    private(set) var accountRetry = 0
    /// Текущие остатки: начальный остаток плюс операции. Обновляются после каждого импорта и правки.
    private(set) var balances: [Account.ID: Money] = [:]
    /// Закончившийся с ошибкой поток можно открыть заново из списка или из формы.
    private(set) var balanceReadFailed = false
    /// Изменение номера перезапускает задачу наблюдения на экране.
    private(set) var balanceRetry = 0
    var errorMessage: String?

    private let repository: any AccountRepository

    init(repository: any AccountRepository) {
        self.repository = repository
    }

    /// Показываем итог только после того, как оба потока доставили один и тот же набор счетов.
    var totals: [Money] {
        guard accounts.count == balances.count else { return [] }
        let known = accounts.compactMap { balance(of: $0) }
        guard known.count == accounts.count else { return [] }
        return Self.totals(known)
    }

    /// Старая форма не может менять удалённый счёт или интерпретировать ввод в новой валюте.
    func currentAccount(for original: Account) -> Account? {
        guard accountState == .ready, original.deletedAt == nil else { return nil }
        return accounts.first { $0.id == original.id && $0.currency == original.currency && $0.deletedAt == nil }
    }

    /// Остаток в валюте счёта, если он уже получен.
    func balance(of account: Account) -> Money? {
        guard let balance = balances[account.id], balance.currency == account.currency else { return nil }
        return balance
    }

    /// После обрыва не оставляем в списке доступные для правки старые строки.
    /// Уже открытый редактор хранит свой черновик отдельно.
    func observe() async {
        guard !Task.isCancelled else { return }
        accountState = .loading
        accounts = []
        do {
            for try await accounts in repository.observeAccounts() {
                guard !Task.isCancelled else { return }
                self.accounts = accounts
                accountState = .ready
            }
        } catch {
            guard !Task.isCancelled else { return }
            accounts = []
            accountState = .failed
        }
    }

    /// Повторное нажатие до первого ответа не открывает ещё одну подписку.
    func retryAccounts() {
        guard accountState == .failed else { return }
        accountState = .loading
        accountRetry += 1
    }

    /// Запрашивает повтор только после сбоя. До первого ответа правка остатка недоступна.
    func retryBalances() {
        guard balanceReadFailed else { return }
        balanceReadFailed = false
        balanceRetry += 1
    }

    /// При ошибке сбрасываем устаревшие остатки и предлагаем повторную загрузку.
    func observeBalances() async {
        guard !Task.isCancelled else { return }
        balanceReadFailed = false
        do {
            for try await balances in repository.observeBalances() {
                guard !Task.isCancelled else { return }
                self.balances = balances
            }
        } catch {
            guard !Task.isCancelled else { return }
            balances = [:]
            balanceReadFailed = true
        }
    }

    /// У нового счёта введённый остаток становится начальным. Форма закрывается только после записи.
    func add(name: String, kind: Account.Kind, currency: Currency, balance: Decimal?) async -> Bool {
        let opening = balance.flatMap { Money(exactly: $0, currency: currency) }
        guard balance == nil || opening != nil else {
            errorMessage = AmountInput.invalidMessage
            return false
        }
        do {
            try await repository.save(Account(name: name, kind: kind, currency: currency, openingBalance: opening))
            return true
        } catch {
            errorMessage = String(localized: "Не удалось сохранить счёт.")
            return false
        }
    }

    /// Повторяем проверку после нажатия кнопки. До успешной записи форма остаётся открытой.
    func update(_ edit: AccountEdit) async -> Bool {
        guard accountState == .ready else {
            errorMessage = String(localized: "Список счетов недоступен. Повторите загрузку.")
            return false
        }
        do {
            guard let current = currentAccount(for: edit.original) else { throw AccountEditError.changed }
            guard let balance = balance(of: current) else {
                errorMessage = String(localized: "Остатки по счетам недоступны. Повторите загрузку.")
                return false
            }
            guard !edit.conflicts(with: current, balance: balance) else { throw AccountEditError.changed }
            try await repository.update(edit)
            return true
        } catch AccountEditError.changed {
            errorMessage = String(localized: "Данные счёта изменились. Проверьте их перед сохранением.")
            return false
        } catch MoneyError.outOfRange {
            errorMessage = String(localized: "Начальный остаток с учётом операций слишком велик. Проверьте сумму.")
            return false
        } catch MoneyError.currencyMismatch(let first, let second) {
            errorMessage = String(localized: "Валюты не совпадают (\(first.code) и \(second.code)). Проверьте остаток по счёту.")
            return false
        } catch {
            errorMessage = String(localized: "Не удалось сохранить счёт.")
            return false
        }
    }

    /// Запрашивает снимок до показа диалога. Если счёт изменился за время чтения,
    /// подписка оборвалась или запрос отменён, не предлагаем подтвердить удаление.
    func prepareDeletion(_ account: Account) async -> AccountDeletionSnapshot? {
        do {
            guard currentAccount(for: account) == account else { throw AccountEditError.changed }
            let snapshot = try await repository.deletionSnapshot(for: account)
            guard !Task.isCancelled else { return nil }
            guard currentAccount(for: account) == account else { throw AccountEditError.changed }
            return snapshot
        } catch {
            if !Task.isCancelled { reportDeletionError(error) }
            return nil
        }
    }

    /// Передаёт в транзакцию именно тот снимок, для которого был показан диалог.
    func delete(_ snapshot: AccountDeletionSnapshot) async {
        do {
            let account = snapshot.account
            guard currentAccount(for: account) == account else { throw AccountEditError.changed }
            try await repository.delete(account.id, matching: snapshot)
        } catch {
            reportDeletionError(error)
        }
    }

    /// Устаревший снимок требует повторной проверки данных. В остальных случаях
    /// не показываем технический текст ошибки хранилища.
    private func reportDeletionError(_ error: any Error) {
        if error is AccountEditError {
            errorMessage = String(localized: "Не удалось удалить счёт. Проверьте актуальные данные и повторите попытку.")
        } else {
            errorMessage = String(localized: "Не удалось удалить счёт.")
        }
    }

    /// Итоги по валютам в порядке появления. Если хотя бы одна сумма не помещается
    /// в Money, не показываем неполную разбивку и общий баланс.
    static func totals(_ balances: [Money]) -> [Money] {
        var order: [Currency] = []
        // Промежуточный итог может быть больше итогового, например у пары переводов.
        var sums: [Currency: Int128] = [:]
        for balance in balances {
            if sums[balance.currency] == nil { order.append(balance.currency) }
            sums[balance.currency, default: 0] += Int128(balance.minorUnits)
        }
        var totals: [Money] = []
        for currency in order {
            guard let units = Int64(exactly: sums[currency, default: 0]) else { return [] }
            totals.append(Money(minorUnits: units, currency: currency))
        }
        return totals
    }
}

public struct AccountsScreen: View {
    @AppStorage(SettingsKey.convertToBaseCurrency) private var convertsToBase = true
    @AppStorage(SettingsKey.baseCurrencyCode) private var baseCurrencyCode = Currency.byn.code
    @Environment(\.scenePhase) private var scenePhase
    @State private var rateDay = ExchangeRateKey.day(for: .now)
    @State private var rates: BalanceRates
    @State private var rateRetry = 0
    @State private var model: AccountsViewModel
    @State private var isAdding = false
    @State private var editing: Account?
    @State private var deletionRequest: Account?
    @State private var accountToDelete: AccountDeletionSnapshot?

    /// Повтор заново открывает поток, в том числе после ошибки чтения кэша.
    private struct RateObservation: Equatable {
        let keys: Set<ExchangeRateKey>
        let retry: Int
    }

    /// Счета с остатками и пересчётом по курсам НБ РБ на сегодня.
    /// Загрузчик пополняет тот же кэш, за которым наблюдает экран.
    public init(
        repository: any AccountRepository,
        observeRates: @escaping @Sendable (Set<ExchangeRateKey>) -> AsyncThrowingStream<[ExchangeRateKey: Decimal], any Error>,
        loadRates: @escaping @Sendable (Set<ExchangeRateKey>) async -> Void
    ) {
        _model = State(initialValue: AccountsViewModel(repository: repository))
        _rates = State(initialValue: BalanceRates(cache: observeRates, load: loadRates))
    }

    public var body: some View {
        let mode: AmountDisplayMode = convertsToBase ? .converted(to: Currency(code: baseCurrencyCode)) : .perCurrency
        let summary = BalanceSummary(totals: model.totals, mode: mode, day: rateDay, rates: rates.values)
        NavigationStack {
            List {
                if model.accountState == .failed || model.balanceReadFailed {
                    AccountReadRetry(model: model)
                } else if !summary.totals.isEmpty {
                    totalsSection(summary)
                }
                Section {
                    ForEach(model.accounts) { account in
                        Button {
                            editing = account
                        } label: {
                            AccountRow(account: account, balance: model.balance(of: account))
                        }
                        .foregroundStyle(.primary)
                        .swipeActions {
                            Button("Удалить", systemImage: "trash", role: .destructive) {
                                deletionRequest = account
                            }
                        }
                    }
                }
            }
            .disabled(deletionRequest != nil)
            .overlay {
                if deletionRequest != nil || (model.accountState == .loading && !model.balanceReadFailed) {
                    ProgressView()
                } else if model.accountState == .ready && model.accounts.isEmpty && !model.balanceReadFailed {
                    FinanceEmptyState(
                        Text("Нет счетов"),
                        systemImage: "creditcard",
                        description: Text("Добавьте карту, счёт или наличные")
                    )
                }
            }
            .navigationTitle("Счета")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Добавить", systemImage: "plus") { isAdding = true }
                }
            }
            .sheet(isPresented: $isAdding) {
                NavigationStack {
                    AddAccountForm(model: model)
                }
            }
            .sheet(item: $editing) { account in
                EditAccountForm(account: account, model: model)
            }
            .task(id: deletionRequest) {
                guard let account = deletionRequest else { return }
                let snapshot = await model.prepareDeletion(account)
                guard !Task.isCancelled, deletionRequest == account else { return }
                accountToDelete = snapshot
                deletionRequest = nil
            }
            .confirmationDialog(
                "Удалить счёт?",
                isPresented: Binding(
                    get: { accountToDelete != nil },
                    set: { if !$0 { accountToDelete = nil } }
                ),
                titleVisibility: .visible,
                presenting: accountToDelete
            ) { snapshot in
                Button("Удалить счёт", role: .destructive) {
                    Task { await model.delete(snapshot) }
                }
            } message: { snapshot in
                Text("Счёт «\(snapshot.account.name)» и все его операции будут удалены.")
            }
            .errorAlert(editing == nil && !isAdding ? $model.errorMessage : .constant(nil))
            .task(id: model.accountRetry) { await model.observe() }
            .task(id: model.balanceRetry) { await model.observeBalances() }
            .task(id: scenePhase) { await updateRateDay() }
            .task(id: RateObservation(keys: summary.requiredRates, retry: rateRetry)) {
                do {
                    try await rates.observe(summary.requiredRates)
                } catch {
                    if !Task.isCancelled {
                        model.errorMessage = String(localized: "Не удалось загрузить курсы валют.")
                    }
                }
            }
        }
    }

    /// После полуночи в Минске и при возврате из фона нужен курс нового дня.
    private func updateRateDay() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = ExchangeRateKey.minsk
        while scenePhase == .active && !Task.isCancelled {
            let now = Date.now
            rateDay = ExchangeRateKey.day(for: now)
            guard let end = calendar.dateInterval(of: .day, for: now)?.end else { return }
            try? await Task.sleep(for: .seconds(end.timeIntervalSince(now)))
        }
    }

    /// Сохраняет разбивку по валютам, кроме случая, когда единственная строка повторяет общий баланс.
    private func totalsSection(_ summary: BalanceSummary) -> some View {
        Section("Итого") {
            if let overall = summary.overall {
                LabeledContent("Общий баланс") { MoneyText(overall, role: .balance) }
                    .font(.headline)
            } else if !summary.missingRates.isEmpty {
                if rates.isLoading(summary.missingRates) {
                    ProgressView("Загрузка курсов…")
                } else {
                    let codes = summary.missingRates.sorted().map(\.currency.code).joined(separator: ", ")
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Для общего баланса не хватает курсов НБ РБ на сегодня (\(codes)).")
                        Button("Повторить загрузку курсов") { rateRetry += 1 }
                            .buttonStyle(.borderless)
                    }
                    .font(.subheadline)
                }
            }
            if summary.totals.count > 1 || summary.totals.first != summary.overall {
                ForEach(summary.totals, id: \.currency) { total in
                    LabeledContent(total.currency.code) { MoneyText(total, role: .balance) }
                }
            }
        }
    }
}

/// Повтор доступен и в уже открытой форме, чтобы не пришлось закрывать её и терять ввод.
private struct AccountReadRetry: View {
    let model: AccountsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.accountState == .failed {
                Text("Список счетов недоступен. Повторите загрузку.")
            }
            if model.balanceReadFailed {
                Text("Остатки по счетам недоступны. Повторите загрузку.")
            }
            Button("Повторить попытку") {
                model.retryAccounts()
                model.retryBalances()
            }
            .buttonStyle(.borderless)
        }
        .font(.subheadline)
    }
}

/// На загрузке и при ошибке показываем валюту счёта. Нулевой баланс должен
/// означать известный остаток, а не отсутствие данных.
private struct AccountRow: View {
    let account: Account
    let balance: Money?

    var body: some View {
        FinanceRow(
            title: Text(account.name), detail: Text(account.kind.title),
            symbol: account.kind.systemImage, tint: .primary
        ) {
            if let balance {
                MoneyText(balance, role: .balance)
            } else {
                Text(account.currency.code).foregroundStyle(.secondary)
            }
        }
    }
}

/// Поле остатка: минус разрешён (кредитная карта), пустое поле — остаток не задан.
private struct BalanceField: View {
    let title: LocalizedStringKey
    @Binding var text: String

    var body: some View {
        TextField(title, text: $text)
            .monospacedDigit()
            #if os(iOS)
            // На `.decimalPad` нет минуса, а остаток кредитки отрицательный.
            .keyboardType(.numbersAndPunctuation)
            #endif
    }
}

/// Одна форма для «Счетов» и первого запуска. В стеке «Обзора» отменой служит кнопка «Назад».
package struct AddAccountForm: View {
    @State private var model: AccountsViewModel
    @State private var isSaving = false
    private let isSheet: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var kind: Account.Kind = .card
    @State private var currency: Currency
    @State private var balanceText = ""

    /// При создании из «Счетов» используем модель списка и прежнее начальное значение валюты.
    init(model: AccountsViewModel) {
        _model = State(initialValue: model)
        _currency = State(initialValue: .byn)
        isSheet = true
    }

    /// На первом запуске предлагаем основную валюту. Правка в форме относится только к счёту.
    package init(repository: any AccountRepository, currency: Currency) {
        _model = State(initialValue: AccountsViewModel(repository: repository))
        _currency = State(initialValue: currency)
        isSheet = false
    }

    private var balance: Decimal? {
        AmountInput.parse(balanceText, allowsNegative: true, currency: currency)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && (balanceText.isEmpty || balance != nil)
    }

    package var body: some View {
        Form {
            TextField("Название", text: $name)
            Picker("Тип", selection: $kind) {
                ForEach(Account.Kind.allCases, id: \.self) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            Picker("Валюта", selection: $currency) {
                ForEach(Currency.supported) { currency in
                    Text(currency.code).tag(currency)
                }
            }
            Section {
                BalanceField(title: "Остаток", text: $balanceText)
                if !balanceText.isEmpty && balance == nil {
                    Text(AmountInput.invalidMessage).foregroundStyle(.red)
                }
            } footer: {
                Text("Сколько сейчас на счёте. Можно оставить пустым и задать позже.")
            }
        }
        .disabled(isSaving)
        .navigationTitle("Новый счёт")
        .toolbar {
            if isSheet {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .disabled(isSaving)
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Сохранить") {
                    guard !isSaving, canSave else { return }
                    let submittedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    isSaving = true
                    Task { [kind, currency, balance] in
                        let saved = await model.add(
                            name: submittedName, kind: kind, currency: currency, balance: balance
                        )
                        isSaving = false
                        if saved { dismiss() }
                    }
                }
                .disabled(isSaving || !canSave)
            }
        }
        .interactiveDismissDisabled(isSaving)
        #if os(iOS)
        .navigationBarBackButtonHidden(isSaving)
        #endif
        .errorAlert($model.errorMessage)
    }
}

/// Форма сохраняет черновик при сбое подписки и закрывается только после успешной записи.
private struct EditAccountForm: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var model: AccountsViewModel
    @State private var draft: AccountDraft
    @State private var isSaving = false

    init(account: Account, model: AccountsViewModel) {
        self.model = model
        _draft = State(initialValue: AccountDraft(account))
    }

    private var current: Account? { model.currentAccount(for: draft.original) }
    private var knownBalance: Money? { current.flatMap { model.balance(of: $0) } }

    /// Первый ввод относится к показанной сумме, даже если подписка уже доставила другую.
    private var balanceText: Binding<String> {
        let displayed = knownBalance
        return Binding(
            get: { draft.enteredBalance ?? displayed.map { AmountInput.signedText(for: $0.decimalValue) } ?? "" },
            set: { draft.setBalanceText($0, current: displayed) }
        )
    }

    private var canSave: Bool {
        guard !isSaving, let current, let knownBalance, let edit = draft.edit else { return false }
        return !edit.conflicts(with: current, balance: knownBalance)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Название", text: $draft.name)
                Picker("Тип", selection: $draft.kind) {
                    ForEach(Account.Kind.allCases, id: \.self) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                LabeledContent("Валюта", value: draft.original.currency.code)
                Section {
                    BalanceField(title: "Текущий остаток", text: balanceText)
                        .disabled(knownBalance == nil)
                    if let text = draft.enteredBalance, !text.isEmpty,
                       AmountInput.money(text, currency: draft.original.currency, allowsNegative: true) == nil {
                        Text(AmountInput.invalidMessage).foregroundStyle(.red)
                    }
                    if model.accountState == .failed || model.balanceReadFailed {
                        AccountReadRetry(model: model)
                    } else if model.accountState == .ready && current == nil {
                        Text("Счёт удалён или его валюта изменилась. Закройте форму и проверьте список счетов.")
                    } else if knownBalance == nil {
                        ProgressView()
                    }
                } footer: {
                    Text("Остаток считается по операциям. Если он разошёлся с банком, введите остаток из приложения банка: операции не изменятся.")
                }
                if let current, let knownBalance, let edit = draft.edit,
                   edit.conflicts(with: current, balance: knownBalance) {
                    Section("Данные счёта изменились. Проверьте их перед сохранением.") {
                        LabeledContent("Название", value: current.name)
                        LabeledContent("Тип") { Text(current.kind.title) }
                        LabeledContent("Текущий остаток") { MoneyText(knownBalance, role: .balance) }
                        Button("Оставить мои правки") {
                            draft.keepChanges(over: current, balance: knownBalance)
                        }
                    }
                }
            }
            .disabled(isSaving)
            .navigationTitle("Счёт")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        guard let edit = draft.edit else { return }
                        isSaving = true
                        Task {
                            let saved = await model.update(edit)
                            isSaving = false
                            if saved { dismiss() }
                        }
                    }
                    .disabled(!canSave)
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .errorAlert($model.errorMessage)
    }
}
