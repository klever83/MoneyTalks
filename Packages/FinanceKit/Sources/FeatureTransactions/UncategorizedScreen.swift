import Categorization
import DesignSystem
import Domain
import FeatureCategories
import Foundation
import SwiftUI

/// Операции без категории, сгруппированные по мерчанту. Живёт в `TransactionsViewModel`,
/// чтобы список операций показывал, сколько их осталось.
@MainActor
@Observable
final class UncategorizedViewModel {
    private(set) var groups: [UncategorizedReview.Group] = []
    /// Расходы без категории через приложение банка (MOBILE BANK): для отдельного вопроса в анкете.
    private(set) var channels: [QuickReview.ChannelGroup] = []
    /// Расходы по валютам и отдельное число возвратов без категории.
    /// Общий список «Без категории» содержит и другие поступления.
    private(set) var progress = QuickReview.progress([])
    /// Операции уже прочитаны из базы: до этого очередь анкеты пустая не потому, что всё разложено.
    private(set) var isLoaded = false
    /// Последний полный снимок подписки. Для доли трат нужны и уже разобранные покупки.
    @ObservationIgnored private var observed: [FinanceTransaction] = []
    /// Тот же снимок, что в итогах за всю историю, включая уже записанные ответы.
    private var currentItems: [FinanceTransaction] = []
    private typealias Answer = (original: FinanceTransaction, saved: FinanceTransaction)
    /// Подтверждённые базой ответы, для которых подписка пока возвращает исходные строки.
    @ObservationIgnored private var confirmed: [FinanceTransaction.ID: Answer] = [:]
    /// Подсказки по тому же мерчанту из других банков: собираются один раз на изменение операций,
    /// а не на каждой карточке анкеты.
    @ObservationIgnored private var suggestionIndex = QuickReview.SuggestionIndex([])
    @ObservationIgnored private var sessionRules: RuleCategorizer?
    var errorMessage: String?

    private let transactionRepository: any TransactionRepository
    private let ruleRepository: any CategoryRuleRepository
    private let defaults: UserDefaults
    private static let snoozeKey = "quickReview.snoozedUntil"
    private static let deferredKey = "quickReview.deferredChannels"

    init(transactions: any TransactionRepository, rules: any CategoryRuleRepository, defaults: UserDefaults = .standard) {
        transactionRepository = transactions
        ruleRepository = rules
        self.defaults = defaults
    }

    /// Мерчанты, отложенные в анкете: ключ → до какого момента не спрашивать.
    var snoozedUntil: [String: Date] {
        (defaults.dictionary(forKey: Self.snoozeKey) as? [String: Double] ?? [:])
            .mapValues(Date.init(timeIntervalSince1970:))
    }

    /// Очередь анкеты на сейчас: экран анкеты берёт её снимок при открытии.
    func quickQueue(now: Date = .now) -> [UncategorizedReview.Group] {
        QuickReview.queue(groups, snoozedUntil: snoozedUntil, now: now)
    }

    /// После импорта подписка может ещё показывать предыдущую выписку. Для новой
    /// сессии берём свежую историю целиком, включая операции за пределами ленты.
    func startSession(now: Date = .now, allHistory: Bool = false) async -> QuickReviewSession? {
        do {
            let items = try await transactionRepository.transactions(TransactionQuery())
            // Правила нужны только для подсказок к вопросам с кодом продавца.
            // Сбой чтения подсказок не мешает разобрать банковские платежи.
            sessionRules = nil
            if items.contains(where: { $0.mcc != nil && UncategorizedReview.isPending($0) }),
               let rules = try? await ruleRepository.rules() {
                sessionRules = RuleCategorizer(rules: rules)
            }
            try Task.checkCancellation()
            if !isLoaded || !confirmed.isEmpty || items != observed { receive(items) }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = ExchangeRateKey.minsk
            let stores = QuickReview.queue(groups, snoozedUntil: snoozedUntil, now: now, limit: .max)
            let pending = stores.flatMap(\.transactions) + channels.flatMap(\.transactions)
            let months = Set(pending.compactMap { calendar.dateInterval(of: .month, for: $0.bookedAt) })
                .sorted { $0.start > $1.start }
            return session(in: allHistory ? nil : months.first, months: months, now: now)
        } catch is CancellationError {
            return nil
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Вопросы ограничены выбранным месяцем. Подсказки и проверка
    /// принадлежности возврата по-прежнему учитывают всю историю.
    func session(in month: DateInterval?, months: [DateInterval], now: Date = .now) -> QuickReviewSession {
        let questions: [QuickReview.Question]
        if let month {
            let period = month.start..<month.end
            let items = currentItems.filter { period.contains($0.bookedAt) }
            let groups = UncategorizedReview.groups(items, sides: suggestionIndex.sides)
            let payments = QuickReview.channelGroups(items)
            questions = QuickReview.monthlyQuestions(
                merchants: QuickReview.queue(groups, snoozedUntil: snoozedUntil, now: now), channels: payments
            )
        } else {
            questions = QuickReview.questions(
                merchants: quickQueue(now: now), channels: channels,
                deferred: defaults.stringArray(forKey: Self.deferredKey) ?? []
            )
        }
        return QuickReviewSession(review: self, questions: questions, months: months, month: month)
    }

    func progress(in month: DateInterval?) -> QuickReview.Progress {
        guard let month else { return progress }
        let items = currentItems.filter { (month.start..<month.end).contains($0.bookedAt) }
        return QuickReview.Progress(items, sides: suggestionIndex.sides)
    }

    /// Пропуск меняет лишь порядок вопросов. Храним ключи каналов, без сумм и реквизитов.
    func deferChannel(_ channel: QuickReview.ChannelGroup, skipped: Bool) {
        let active = Set(channels.map(\.id))
        var order = (defaults.stringArray(forKey: Self.deferredKey) ?? [])
            .filter { $0 != channel.id && active.contains($0) }
        if skipped { order.append(channel.id) }
        defaults.set(order, forKey: Self.deferredKey)
    }

    func side(of transaction: FinanceTransaction) -> FinanceCategory.Kind? {
        suggestionIndex.sides.side(of: transaction)
    }

    func suggestions(for group: UncategorizedReview.Group, categories: [FinanceCategory]) -> [FinanceCategory.ID] {
        QuickReview.suggestions(for: group, index: suggestionIndex, categories: categories, rules: sessionRules)
    }

    /// После отсрочки мерчант не попадёт в анкету 30 дней. Просроченные отметки заодно чистятся.
    func snooze(_ group: UncategorizedReview.Group, now: Date = .now) {
        guard group.isExpense, let key = group.reviewKey else { return }
        var stored = (defaults.dictionary(forKey: Self.snoozeKey) as? [String: Double] ?? [:])
            .filter { $0.value > now.timeIntervalSince1970 }
        stored[key] = now.addingTimeInterval(QuickReview.snoozeInterval).timeIntervalSince1970
        defaults.set(stored, forKey: Self.snoozeKey)
    }

    /// После успешной записи исключает выбранные платежи из расходов и очереди вопросов.
    @discardableResult
    func markAsTransfers(_ channel: QuickReview.ChannelGroup) async -> Bool {
        await save(QuickReview.markAsTransfers(channel), replacing: channel.transactions)
    }

    /// Разные решения внутри одного канала сохраняются одной транзакцией.
    /// Пустой выбор или идентификатор из другой карточки отклоняет весь ответ.
    func saveChannel(
        _ channel: QuickReview.ChannelGroup,
        answers: [FinanceTransaction.ID: QuickReview.ChannelAnswer]
    ) async -> Bool {
        guard let selected = channel.selecting(Set(answers.keys)),
              selected.transactions.count == answers.count else { return false }
        let updated = selected.transactions.compactMap { answers[$0.id]?.applying(to: $0) }
        return await save(updated, replacing: selected.transactions)
    }

    /// Число отмеченных переводов на свои счета и их точная сумма по каждой валюте.
    func transfersSummary(_ channel: QuickReview.ChannelGroup) -> String {
        let sum = channel.currencyTotals.map { $0.negated.reviewAmount }.joined(separator: ", ")
        return String(localized: "Операций: \(channel.transactions.count), на сумму \(sum). Они не попадут в расходы. Отметку можно снять в карточке операции: «Это не перевод».")
    }

    /// Закрепляет категорию только за выбранными платежами и сразу обновляет итог.
    @discardableResult
    func assign(_ channel: QuickReview.ChannelGroup, to categoryID: FinanceCategory.ID) async -> Bool {
        await save(QuickReview.assign(channel, to: categoryID), replacing: channel.transactions)
    }

    /// Возвращает успех только после записи и обновления итога. При ошибке карточка остаётся для повтора.
    private func save(
        _ transactions: [FinanceTransaction], replacing originals: [FinanceTransaction],
        rule: CategoryRule? = nil, checking dependencies: [FinanceTransaction] = []
    ) async -> Bool {
        do {
            try await transactionRepository.saveReview(transactions, replacing: originals, rule: rule, checking: dependencies)
            for (original, saved) in zip(originals, transactions) {
                confirmed[original.id] = (original, saved)
            }
            refresh(afterSave: true)
            return true
        } catch CategoryError.unavailable {
            errorMessage = String(localized: "Эта категория больше недоступна. Выберите другую категорию.")
            return false
        } catch TransactionReviewError.changed {
            errorMessage = String(localized: "Операции изменились. Откройте список заново.")
            return false
        } catch {
            errorMessage = String(localized: "Не удалось сохранить результаты разбора операций.")
            return false
        }
    }

    /// Размер полного списка для ручного разбора. Включает поступления и возвраты.
    var count: Int { groups.reduce(0) { $0 + $1.transactions.count } }
    var merchants: [UncategorizedReview.Group] { groups.filter(\.canCreateRule) }
    var singles: [UncategorizedReview.Group] { groups.filter { !$0.canCreateRule } }

    func observe() async {
        do {
            for try await items in transactionRepository.observeTransactions(TransactionQuery()) {
                receive(items)
            }
        } catch {
            errorMessage = String(localized: "Не удалось загрузить операции.")
        }
    }

    /// Принимает полный снимок из подписки, включая операции с категорией.
    func receive(_ items: [FinanceTransaction]) {
        observed = items
        refresh()
        isLoaded = true
    }

    /// Применяет ответ только к точной копии исходной строки. Следующая правка, отмена
    /// перевода или удаление из базы имеют приоритет над уже показанным ответом.
    private func refresh(afterSave: Bool = false) {
        var items = observed
        if !confirmed.isEmpty {
            var pending: [FinanceTransaction.ID: Answer] = [:]
            for index in items.indices {
                let item = items[index]
                guard let answer = confirmed[item.id], item == answer.original else { continue }
                items[index] = answer.saved
                pending[item.id] = answer
            }
            confirmed = pending
        }
        // Если подписка опередила возврат из saveReview, итог уже пересчитан.
        if afterSave && confirmed.isEmpty { return }
        currentItems = items
        suggestionIndex = QuickReview.SuggestionIndex(items)
        groups = UncategorizedReview.groups(items, sides: suggestionIndex.sides)
        channels = QuickReview.channelGroups(items)
        progress = QuickReview.Progress(items, sides: suggestionIndex.sides)
    }

    /// Сохраняет ответ по группе и обновляет итог до перехода к следующей карточке.
    @discardableResult
    func assign(
        _ group: UncategorizedReview.Group, to categoryID: FinanceCategory.ID, always: Bool,
        onSaved: (_ ruleSaved: Bool) -> Void = { _ in }
    ) async -> Bool {
        do {
            let rules = try await ruleRepository.rules()
            let assignment = UncategorizedReview.assign(group, to: categoryID, always: always, rules: rules)
            let saved = await save(
                assignment.updated, replacing: group.transactions,
                rule: assignment.rule, checking: group.supportingPurchases
            )
            guard saved else { return false }
            if let rule = assignment.rule {
                // При смене месяца анкета использует тот же снимок подсказок.
                sessionRules = RuleCategorizer(rules: rules.filter { $0.id != rule.id } + [rule])
            }
            onSaved(assignment.rule != nil)
            return true
        } catch {
            errorMessage = String(localized: "Не удалось загрузить правила категорий.")
            return false
        }
    }
}

/// Экран «Без категории»: мерчант за мерчантом, категория в одно касание.
struct UncategorizedScreen: View {
    let model: TransactionsViewModel
    @State private var selected: UncategorizedReview.Group?
    @State private var confirmation: String?
    @State private var isQuickReviewPresented = false

    private var review: UncategorizedViewModel { model.review }

    var body: some View {
        // Обе секции и пустое состояние читают один снимок при каждом обновлении экрана.
        let merchants = review.merchants
        let singles = review.singles
        List {
            if !merchants.isEmpty {
                Section {
                    ForEach(merchants) { group in
                        row(group)
                    }
                } header: {
                    Text("По мерчантам")
                }
            }
            if !singles.isEmpty {
                Section {
                    ForEach(singles) { group in
                        row(group)
                    }
                } header: {
                    Text("Без названия мерчанта")
                } footer: {
                    Text("Платежи из приложения банка, ЕРИП и переводы: по выписке не видно, за что они, поэтому они разбираются по одной.")
                }
            }
        }
        .buttonStyle(.plain)
        .overlay {
            if merchants.isEmpty && singles.isEmpty {
                FinanceEmptyState(
                    Text("Всё разложено"),
                    systemImage: "checkmark.circle",
                    description: Text("Операций без категории нет")
                )
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selected == nil, let confirmation {
                Label(confirmation, systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .task(id: confirmation) {
                        AccessibilityNotification.Announcement(confirmation).post()
                        do { try await Task.sleep(for: .seconds(4)) } catch { return }
                        self.confirmation = nil
                    }
            }
        }
        .navigationTitle("Без категории")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("По одному") {
                    confirmation = nil
                    isQuickReviewPresented = true
                }
                .disabled(!merchants.contains(where: \.isExpense) && review.channels.isEmpty)
            }
        }
        .sheet(isPresented: $isQuickReviewPresented) {
            QuickReviewView(model: model)
        }
        .sheet(item: $selected) { group in
            let side = group.transactions.first.flatMap { review.side(of: $0) }
            AssignCategorySheet(group: group, model: model, side: side) { category, always in
                await review.assign(group, to: category.id, always: always) { ruleSaved in
                    confirmation = ruleSaved
                        ? String(localized: "Запомнили категорию «\(category.displayName)» для этого места")
                        : String(localized: "Назначили категорию «\(category.displayName)»")
                }
            }
            .errorAlert(Binding(get: { review.errorMessage }, set: { review.errorMessage = $0 }))
        }
        .errorAlert(Binding(
            get: { isQuickReviewPresented || selected != nil ? nil : review.errorMessage },
            set: { review.errorMessage = $0 }
        ))
    }

    private func row(_ group: UncategorizedReview.Group) -> some View {
        Button {
            confirmation = nil
            selected = group
        } label: {
            UncategorizedGroupRow(group: group)
        }
    }
}

private struct UncategorizedGroupRow: View {
    let group: UncategorizedReview.Group

    private var detail: Text {
        if group.transactions.count == 1, let transaction = group.transactions.first {
            Text(transaction.bookedAt, format: .dateTime.day().month().year())
        } else {
            Text("Операций: \(group.transactions.count)")
        }
    }

    var body: some View {
        FinanceRow(title: Text(group.title + (group.mcc.map { " · MCC \($0)" } ?? "")), detail: detail) {
            ForEach(group.currencyTotals, id: \.currency) { total in
                if let money = total.money {
                    MoneyText(money)
                } else {
                    Text(total.reviewAmount).monospacedDigit()
                }
            }
        }
    }
}

/// Лист закрывается только после записи и обновления группы. При ошибке можно
/// повторить действие с тем же значением «Всегда так».
private struct AssignCategorySheet: View {
    @Environment(\.dismiss) private var dismiss
    let group: UncategorizedReview.Group
    let model: TransactionsViewModel
    let side: FinanceCategory.Kind?
    let onAssign: (FinanceCategory, Bool) async -> Bool
    @State private var saving = false
    @State private var always = true
    @State private var creation: CategoryCreation?
    @State private var createdID: FinanceCategory.ID?

    private let preview = 3

    var body: some View {
        let categories = model.pickerCategories(kind: side)
        NavigationStack {
            List {
                Section {
                    ForEach(group.transactions.prefix(preview)) { transaction in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(transaction.merchantRaw)
                                    .font(.subheadline)
                                    .lineLimit(3)
                                Text(transaction.bookedAt, format: .dateTime.day().month().year())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            MoneyText(transaction.amount)
                        }
                    }
                    if group.transactions.count > preview {
                        Text("Ещё операций: \(group.transactions.count - preview)")
                            .foregroundStyle(.secondary)
                    }
                }
                if let key = group.merchantKey {
                    Section {
                        Toggle("Всегда так для «\(key.capitalized)»", isOn: $always)
                    } footer: {
                        if always {
                            let side: FinanceCategory.Kind = group.isExpense ? .expense : .income
                            Text(side.ruleScope(group.transactions.count))
                            if let mcc = group.mcc {
                                Text("Ответ запомнится для этого магазина с кодом MCC \(String(mcc)).")
                            }
                        } else {
                            Text("Операций: \(group.transactions.count)")
                        }
                    }
                }
                Section("Категория") {
                    if let createdID, let created = categories.first(where: { $0.category.id == createdID })?.category {
                        Label("Категория создана", systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button { assign(created) } label: {
                            Label("Назначить «\(created.displayName)»", systemImage: created.systemImage)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    createCategory
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(categories.filter { $0.category.id != createdID }, id: \.category.id) { item in
                        Button { assign(item.category) } label: {
                            CategoryPickerLabel(category: item.category, depth: item.depth)
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
            .disabled(saving)
            .navigationTitle(group.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }.disabled(saving)
                }
                if saving {
                    ToolbarItem(placement: .primaryAction) { ProgressView() }
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .sheet(item: $creation) { form in
            form.editor { category in
                // Пока записана только категория. Повтор назначения использует тот же ID
                // и текущее «Всегда так», не вызывая редактор повторно.
                model.didCreateCategory(category)
                createdID = category.id
            }
        }
    }

    @ViewBuilder
    private var createCategory: some View {
        if let side {
            Button("Создать категорию", systemImage: "plus.circle") {
                creation = model.newCategory(kind: side)
            }
        } else {
            Menu {
                Button("Категория расходов") { creation = model.newCategory(kind: .expense) }
                Button("Категория доходов") { creation = model.newCategory(kind: .income) }
            } label: {
                Label("Создать категорию", systemImage: "plus.circle")
            }
        }
    }

    private func assign(_ category: FinanceCategory) {
        guard !saving else { return }
        saving = true
        let remember = always && group.canCreateRule
        Task {
            if await onAssign(category, remember) {
                dismiss()
            } else {
                saving = false
            }
        }
    }
}
