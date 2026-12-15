import Categorization
import DesignSystem
import Domain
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
    /// Правила и стороны категорий для пересчёта по последнему снимку без повторного чтения базы.
    @ObservationIgnored private var observedRules: [CategoryRule.ID: CategoryRule] = [:]
    @ObservationIgnored private var categoryKinds: [FinanceCategory.ID: FinanceCategory.Kind] = [:]
    private typealias Answer = (original: FinanceTransaction, saved: FinanceTransaction, rule: CategoryRule?)
    /// Подтверждённые базой ответы, для которых подписка пока возвращает исходные строки.
    @ObservationIgnored private var confirmed: [FinanceTransaction.ID: Answer] = [:]
    /// Подсказки по тому же мерчанту из других банков: собираются один раз на изменение операций,
    /// а не на каждой карточке анкеты.
    @ObservationIgnored private var suggestionIndex = QuickReview.SuggestionIndex([])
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

    /// Сроки пропусков по ключу магазина или отдельного вопроса по счёту и MCC.
    var snoozedUntil: [String: Date] {
        (defaults.dictionary(forKey: Self.snoozeKey) as? [String: Double] ?? [:])
            .mapValues(Date.init(timeIntervalSince1970:))
    }

    /// При открытии анкеты определяет порядок вопросов с учётом «Не знаю».
    /// Дальше экран находит актуальную группу в полном списке по операциям.
    func quickQueue(now: Date = .now) -> [UncategorizedReview.Group] {
        QuickReview.queue(groups, snoozedUntil: snoozedUntil, now: now)
    }

    /// После импорта подписка может ещё показывать предыдущую выписку. Для новой
    /// сессии нужны и операции за пределами ленты, и правила без исходных покупок.
    func startSession(now: Date = .now) async -> QuickReviewSession? {
        do {
            let items = try await transactionRepository.transactions(TransactionQuery())
            try await receiveWithRules(items)
            let questions = QuickReview.questions(
                merchants: quickQueue(now: now), channels: channels,
                deferred: defaults.stringArray(forKey: Self.deferredKey) ?? []
            )
            return QuickReviewSession(review: self, questions: questions)
        } catch is CancellationError {
            return nil
        } catch {
            errorMessage = String(localized: "Не удалось загрузить операции.")
            return nil
        }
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

    /// Возвращает варианты из текущего снимка с учётом видимости категорий.
    func suggestions(for group: UncategorizedReview.Group, categories: [FinanceCategory]) -> [FinanceCategory.ID] {
        QuickReview.suggestions(for: group, index: suggestionIndex, categories: categories)
    }

    /// «Не знаю» откладывает вопрос на 30 дней. При конфликте остальные счета
    /// и коды того же магазина остаются в очереди. Просроченные отметки удаляем.
    func snooze(_ group: UncategorizedReview.Group, now: Date = .now) {
        guard let key = group.snoozeKey else { return }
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
                confirmed[original.id] = (original, saved, rule)
            }
            refresh(afterSave: true)
            return true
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

    /// Проверяем конфликты по сохранённым правилам, даже если исходную
    /// выписку откатили. Индекс истории один на весь снимок операций.
    func observe() async {
        do {
            for try await items in transactionRepository.observeTransactions(TransactionQuery()) {
                try await receiveWithRules(items)
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = String(localized: "Не удалось загрузить операции.")
        }
    }

    /// Правило может измениться без изменения самих операций. При повторном
    /// открытии используем прежний индекс только при совпадении всех трёх наборов.
    private func receiveWithRules(_ items: [FinanceTransaction]) async throws {
        let kinds = try await ruleRepository.categoryKinds()
        let rules = try await ruleRepository.rules()
        try Task.checkCancellation()
        let byID = Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) })
        guard !isLoaded || !confirmed.isEmpty || items != observed
                || categoryKinds != kinds || observedRules != byID else { return }
        categoryKinds = kinds
        observedRules = byID
        receive(items)
    }

    /// Принимает полный снимок из подписки, включая операции с категорией.
    func receive(_ items: [FinanceTransaction]) {
        observed = items
        refresh()
        isLoaded = true
    }

    /// Применяет ответ только к точной копии исходной строки. Следующая правка, отмена
    /// перевода или удаление из базы имеют приоритет над уже показанным ответом.
    /// До уведомления о записи учитываем также сохранённое правило. Иначе следующая
    /// карточка могла бы потерять конфликт с решением для другого счёта.
    private func refresh(afterSave: Bool = false) {
        var items = observed
        var rules = observedRules
        if !confirmed.isEmpty {
            var pending: [FinanceTransaction.ID: Answer] = [:]
            for index in items.indices {
                let item = items[index]
                guard let answer = confirmed[item.id], item == answer.original else { continue }
                items[index] = answer.saved
                if let rule = answer.rule { rules[rule.id] = rule }
                pending[item.id] = answer
            }
            confirmed = pending
        }
        // Если подписка опередила возврат из saveReview, итог уже пересчитан.
        if afterSave && confirmed.isEmpty { return }
        suggestionIndex = QuickReview.SuggestionIndex(items, categoryKinds: categoryKinds)
        groups = UncategorizedReview.groups(items, rules: Array(rules.values), index: suggestionIndex)
        channels = QuickReview.channelGroups(items)
        progress = QuickReview.Progress(items, sides: suggestionIndex.sides)
    }

    /// Сохраняет ответ по группе и обновляет итог до перехода к следующей карточке.
    /// При конфликте другие счета и MCC останутся отдельными вопросами, даже если название совпало.
    @discardableResult
    func assign(_ group: UncategorizedReview.Group, to categoryID: FinanceCategory.ID, always: Bool) async -> Bool {
        do {
            let assignment = UncategorizedReview.assign(
                group, to: categoryID, always: always,
                rules: try await ruleRepository.rules()
            )
            return await save(
                assignment.updated, replacing: group.transactions,
                rule: assignment.rule, checking: group.supportingPurchases
            )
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
    @State private var isQuickReviewPresented = false

    private var review: UncategorizedViewModel { model.review }

    var body: some View {
        List {
            if !review.merchants.isEmpty {
                Section {
                    ForEach(review.merchants) { group in
                        Button { selected = group } label: { UncategorizedGroupRow(group: group) }
                    }
                } header: {
                    Text("По мерчантам")
                }
            }
            if !review.singles.isEmpty {
                Section {
                    ForEach(review.singles) { group in
                        Button { selected = group } label: { UncategorizedGroupRow(group: group) }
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
            if review.groups.isEmpty {
                ContentUnavailableView(
                    "Всё разложено",
                    systemImage: "checkmark.circle",
                    description: Text("Операций без категории нет")
                )
            }
        }
        .navigationTitle("Без категории")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("По одному") { isQuickReviewPresented = true }
                    .disabled(!review.merchants.contains(where: \.isExpense) && review.channels.isEmpty)
            }
        }
        .sheet(isPresented: $isQuickReviewPresented) {
            QuickReviewView(model: model)
        }
        .sheet(item: $selected) { group in
            let side = group.transactions.first.flatMap { review.side(of: $0) }
            AssignCategorySheet(group: group, model: model, categories: model.pickerCategories(kind: side)) { categoryID, always in
                Task { await review.assign(group, to: categoryID, always: always) }
            }
        }
        .errorAlert(Binding(
            get: { isQuickReviewPresented ? nil : review.errorMessage },
            set: { review.errorMessage = $0 }
        ))
    }
}

private struct UncategorizedGroupRow: View {
    let group: UncategorizedReview.Group

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(group.title)
                    .lineLimit(2)
                if group.conflict != nil {
                    Label("Нужен выбор категории", systemImage: "questionmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Group {
                    if group.transactions.count == 1, let transaction = group.transactions.first {
                        Text(transaction.bookedAt, format: .dateTime.day().month().year())
                    } else {
                        Text("Операций: \(group.transactions.count)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing) {
                ForEach(group.currencyTotals, id: \.currency) { total in
                    if let money = total.money {
                        MoneyText(money)
                    } else {
                        Text(total.reviewAmount).monospacedDigit()
                    }
                }
            }
        }
        .contentShape(Rectangle())
    }
}

/// Одинаковое объяснение в анкете и полном разборе. Показываем счёт и MCC
/// текущих операций, чтобы человек мог отличить их от прежнего решения.
struct MerchantConflictNotice: View {
    let group: UncategorizedReview.Group
    let model: TransactionsViewModel
    let conflict: MerchantConflict

    /// В пояснении называем только варианты, доступные в списке выбора этой группы.
    var alternatives: [String] {
        let visible = model.pickerCategories(isExpense: group.isExpense).map(\.category)
        return conflict.categories.compactMap { id in visible.first { $0.id == id }?.displayName }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            let names = alternatives
            // Если категория кода неизвестна или скрыта, в пояснении нет MCC.
            // Для различения вопросов одного счёта показываем его отдельной строкой.
            let explainedCode = names.count == 2 ? conflict.conflictingMCC : nil
            switch conflict.reason {
            case .mcc:
                if let code = explainedCode {
                    Text("В правиле — «\(names[0])». MCC \(String(code)) указывает на «\(names[1])». Выбери категорию для этого счёта.")
                } else {
                    Text("Не удалось подтвердить категорию по коду продавца (MCC). Выбери категорию для этого счёта.")
                }
            case .categories:
                Text("У этого продавца встречаются разные категории. Выбери подходящую для этого счёта.")
                if !names.isEmpty {
                    Text(names.joined(separator: " · ")).fontWeight(.medium)
                }
            case .ruleScope:
                // Категория у счетов одна. Различить прежние решения помогают счёт и MCC ниже.
                Text("Нужен выбор категории")
            case .weakKey where !group.canCreateRule:
                Text("По названию нельзя точно определить продавца. Выбор касается только этой операции.")
            case .weakKey, .keyVersion:
                // Ненадёжным мог быть только прежний ключ. Новое полное имя
                // уже позволяет запомнить ответ для этого продавца.
                Text("Изменился способ распознавания названия. Подтверди категорию для этого счёта.")
            }
            if let item = group.transactions.first {
                if let account = model.account(for: item) { Text(account.name) }
                if let code = item.mcc, code != explainedCode {
                    LabeledContent("MCC", value: String(code))
                }
            }
        }
        .font(.subheadline)
    }
}

/// Выбор категории для группы. Касание категории сразу применяет её и закрывает лист.
private struct AssignCategorySheet: View {
    @Environment(\.dismiss) private var dismiss
    let group: UncategorizedReview.Group
    let model: TransactionsViewModel
    let categories: [(category: FinanceCategory, depth: Int)]
    let onAssign: (FinanceCategory.ID, Bool) -> Void
    @State private var always = true

    private let preview = 3

    /// Варианты конфликта видны первыми, но сам выбор идёт после переключателя
    /// «Всегда так». Остальные категории остаются в порядке дерева.
    private var choices: [(category: FinanceCategory, depth: Int)] {
        guard let ids = group.conflict?.categories, !ids.isEmpty else { return categories }
        let first = ids.compactMap { id in categories.first { $0.category.id == id } }
        return first + categories.filter { !ids.contains($0.category.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                if let conflict = group.conflict {
                    Section {
                        MerchantConflictNotice(group: group, model: model, conflict: conflict)
                    }
                }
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
                        } else {
                            Text("Операций: \(group.transactions.count)")
                        }
                    }
                }
                Section("Категория") {
                    ForEach(choices, id: \.category.id) { item in
                        Button {
                            onAssign(item.category.id, always && group.canCreateRule)
                            dismiss()
                        } label: {
                            CategoryPickerLabel(category: item.category, depth: item.depth)
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
            .navigationTitle(group.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
            }
        }
    }
}
