import DesignSystem
import Domain
import SwiftUI

@MainActor
@Observable
final class AccountsViewModel {
    private(set) var accounts: [Account] = []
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

    /// Остаток в валюте счёта, если он уже получен.
    func balance(of account: Account) -> Money? {
        guard let balance = balances[account.id], balance.currency == account.currency else { return nil }
        return balance
    }

    /// Наблюдает за списком действующих счетов.
    func observe() async {
        do {
            for try await accounts in repository.observeAccounts() {
                guard !Task.isCancelled else { return }
                self.accounts = accounts
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = String(localized: "Не удалось загрузить счета.")
        }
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

    /// Новый счёт: введённый остаток становится начальным, операций у счёта ещё нет.
    func add(name: String, kind: Account.Kind, currency: Currency, balance: Decimal?) async {
        let opening = balance.map { Money($0, currency: currency) }
        await save(Account(name: name, kind: kind, currency: currency, openingBalance: opening))
    }

    /// Возвращает true только после записи всей правки. Если остаток пропал между нажатием
    /// кнопки и сохранением, оставляем форму открытой и не записываем даже название и тип.
    @discardableResult
    func update(_ account: Account, name: String, kind: Account.Kind, currentBalance: Decimal?) async -> Bool {
        guard let knownBalance = balance(of: account) else {
            errorMessage = String(localized: "Остатки по счетам недоступны. Повторите загрузку.")
            return false
        }
        do {
            let updated = try Self.edited(
                account, name: name, kind: kind,
                currentBalance: currentBalance, knownBalance: knownBalance
            )
            return await save(updated)
        } catch {
            switch error {
            case let .currencyMismatch(first, second):
                errorMessage = String(localized: "Валюты не совпадают (\(first.code) и \(second.code)). Проверьте остаток по счёту.")
            }
            return false
        }
    }

    func delete(_ account: Account) async {
        do {
            try await repository.delete(account.id)
        } catch {
            errorMessage = String(localized: "Не удалось удалить счёт.")
        }
    }

    /// При отказе репозитория сообщаем об ошибке и не подтверждаем сохранение.
    @discardableResult
    private func save(_ account: Account) async -> Bool {
        do {
            try await repository.save(account)
            return true
        } catch {
            errorMessage = String(localized: "Не удалось сохранить счёт.")
            return false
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

    /// Новый текущий остаток корректирует начальный относительно известного остатка.
    /// Пустое или нетронутое поле сохраняет прежний начальный остаток.
    static func edited(
        _ account: Account, name: String, kind: Account.Kind,
        currentBalance: Decimal?, knownBalance: Money
    ) throws(MoneyError) -> Account {
        var updated = account
        updated.name = name
        updated.kind = kind
        if let currentBalance {
            let target = Money(currentBalance, currency: account.currency)
            if target != knownBalance {
                updated = try updated.withCurrentBalance(target, current: knownBalance)
            }
        }
        return updated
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
    @State private var accountToDelete: Account?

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
                if model.balanceReadFailed {
                    BalanceRetry(model: model)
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
                                accountToDelete = account
                            }
                        }
                    }
                }
            }
            .overlay {
                if model.accounts.isEmpty && !model.balanceReadFailed {
                    ContentUnavailableView(
                        "Нет счетов",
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
                AddAccountForm { name, kind, currency, balance in
                    Task { await model.add(name: name, kind: kind, currency: currency, balance: balance) }
                }
            }
            .sheet(item: $editing) { account in
                EditAccountForm(account: account, model: model)
            }
            .confirmationDialog(
                "Удалить счёт?",
                isPresented: Binding(
                    get: { accountToDelete != nil },
                    set: { if !$0 { accountToDelete = nil } }
                ),
                titleVisibility: .visible,
                presenting: accountToDelete
            ) { account in
                Button("Удалить счёт", role: .destructive) {
                    Task { await model.delete(account) }
                }
            } message: { account in
                Text("Счёт «\(account.name)» и все его операции будут удалены.")
            }
            .errorAlert(editing == nil ? $model.errorMessage : .constant(nil))
            .task { await model.observe() }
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
                LabeledContent("Общий баланс") { BalanceText(balance: overall) }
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
                    LabeledContent(total.currency.code) { BalanceText(balance: total) }
                }
            }
        }
    }
}

/// Повтор доступен и в уже открытой форме, чтобы не пришлось закрывать её и терять ввод.
private struct BalanceRetry: View {
    let model: AccountsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Остатки по счетам недоступны. Повторите загрузку.")
            Button("Повторить попытку") { model.retryBalances() }
                .buttonStyle(.borderless)
        }
        .font(.subheadline)
    }
}

/// Остаток без «доходного» цвета: положительный остаток — не доход. Отрицательный выделяется.
private struct BalanceText: View {
    let balance: Money

    var body: some View {
        Text(balance.formatted())
            .monospacedDigit()
            .foregroundStyle(balance.isNegative ? Color.red : Color.primary)
    }
}

private struct AccountRow: View {
    let account: Account
    let balance: Money?

    var body: some View {
        Label {
            HStack {
                VStack(alignment: .leading) {
                    Text(account.name)
                    Text(account.kind.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let balance {
                    BalanceText(balance: balance)
                } else {
                    Text(account.currency.code)
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: account.kind.systemImage)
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

private struct AddAccountForm: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var kind: Account.Kind = .card
    @State private var currency: Currency = .byn
    @State private var balanceText = ""

    let onSave: (String, Account.Kind, Currency, Decimal?) -> Void

    private var balance: Decimal? {
        AmountInput.parse(balanceText, allowsNegative: true)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && (balanceText.isEmpty || balance != nil)
    }

    var body: some View {
        NavigationStack {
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
                } footer: {
                    Text("Сколько сейчас на счёте. Можно оставить пустым и задать позже.")
                }
            }
            .navigationTitle("Новый счёт")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        onSave(name.trimmingCharacters(in: .whitespaces), kind, currency, balance)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}

/// Форма сохраняет черновик при сбое подписки и закрывается только после успешной записи.
private struct EditAccountForm: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var model: AccountsViewModel
    private let account: Account
    @State private var name: String
    @State private var kind: Account.Kind
    @State private var enteredBalance: String?
    @State private var isSaving = false

    init(account: Account, model: AccountsViewModel) {
        self.account = account
        self.model = model
        _name = State(initialValue: account.name)
        _kind = State(initialValue: account.kind)
    }

    private var knownBalance: Money? { model.balance(of: account) }

    /// До первого ввода показываем последнее значение из потока, после — только ввод пользователя.
    private var balanceText: Binding<String> {
        Binding(
            get: { enteredBalance ?? knownBalance.map { AmountInput.signedText(for: $0.decimalValue) } ?? "" },
            set: { enteredBalance = $0 }
        )
    }

    private var balance: Decimal? {
        enteredBalance.flatMap { AmountInput.parse($0, allowsNegative: true) }
    }

    private var canSave: Bool {
        !isSaving && knownBalance != nil && !name.trimmingCharacters(in: .whitespaces).isEmpty
            && ((enteredBalance ?? "").isEmpty || balance != nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Название", text: $name)
                Picker("Тип", selection: $kind) {
                    ForEach(Account.Kind.allCases, id: \.self) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                LabeledContent("Валюта", value: account.currency.code)
                Section {
                    BalanceField(title: "Текущий остаток", text: balanceText)
                        .disabled(knownBalance == nil)
                    if model.balanceReadFailed {
                        BalanceRetry(model: model)
                    } else if knownBalance == nil {
                        ProgressView()
                    }
                } footer: {
                    Text("Остаток считается по операциям. Если он разошёлся с банком, введите остаток из приложения банка: операции не изменятся.")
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
                        isSaving = true
                        Task {
                            let saved = await model.update(
                                account, name: name.trimmingCharacters(in: .whitespaces), kind: kind, currentBalance: balance
                            )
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
