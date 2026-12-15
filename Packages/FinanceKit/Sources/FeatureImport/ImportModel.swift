import CryptoKit
import Domain
import Foundation
import StatementImport
import UniformTypeIdentifiers

/// Импорт выписки: файл → банк → превью → сохранение.
@MainActor
@Observable
final class ImportModel {
    /// Этап импорта. При неудаче хранит сообщение и все найденные причины пропуска строк.
    enum Phase: Equatable {
        case idle
        case working
        case choosingBank
        case preview
        case done(imported: Int)
        /// Предупреждения остаются отдельными строками, даже если ни одной операции для превью нет.
        case failed(String, warnings: [ParseWarning] = [])
    }

    /// При неоднозначной маске пользователь выбирает получателя, включая создание нового счёта.
    enum Target: Hashable {
        case choose
        case new
        case existing(Account.ID)
    }

    struct BankOption: Identifiable {
        var id: String { parser.id.rawValue }
        var name: String { parser.bank.displayName }
        let parser: any StatementParser
    }

    private(set) var phase: Phase = .idle
    private(set) var accounts: [Account] = []
    private(set) var bankOptions: [BankOption] = []
    private(set) var plan: ImportPlan?
    private(set) var categories = PreviewCategories([])
    private(set) var proposedAccount: Account?
    private(set) var fileName = ""
    private(set) var target: Target = .new
    /// Исходный снимок остаётся тем же при пересчётах категорий и переключении счетов.
    private(set) var accountSelection: ImportAccountSelection?
    /// Отдельный выбор для текущего файла и получателя, не зависит от отметок повторов.
    private(set) var rememberAccount = false
    /// Идёт пересчёт превью: подтверждать нельзя, план ещё старый.
    private(set) var isPlanning = false
    /// Прошлые импорты, новые сверху: их можно откатить.
    private(set) var batches: [ImportBatch] = []
    /// Этот же файл уже импортирован: превью предупреждает.
    private(set) var alreadyImported: ImportBatch?
    var errorMessage: String?
    private var fileHash: String?
    private var generation = 0
    private var document: StatementDocument?
    private var statement: ParsedStatement?
    private var bank: BankInfo?
    private var excluded: Set<UUID> = []
    private var categoryEdits: [FinanceTransaction.ID: PreviewCategoryEdit] = [:]
    private var batchID = UUID()
    /// Переключение связи в превью не должно подтверждать появление второго счёта.
    private var initialAccountIDs: Set<Account.ID> = []
    private var matchingAccountIDs: Set<Account.ID> {
        Set(targetAccounts.filter { $0.bankID == proposedAccount?.bankID }.map(\.id))
    }

    let allowedContentTypes: [UTType]
    private let registry: ParserRegistry
    private let accountRepository: any AccountRepository
    private let transactionRepository: any TransactionRepository
    private let importRepository: any ImportRepository
    private let categoryRepository: any CategoryRepository
    private let categorizer: any TransactionCategorizer

    init(
        registry: ParserRegistry,
        accounts: any AccountRepository,
        transactions: any TransactionRepository,
        imports: any ImportRepository,
        categories: any CategoryRepository,
        categorizer: any TransactionCategorizer
    ) {
        self.registry = registry
        let formats = Set(registry.parsers.flatMap(\.formats))
        // Только форматы, для которых есть и чтение файла, и парсер банка.
        allowedContentTypes = (formats.contains(.pdf) ? [.pdf] : [])
            + (formats.contains(.csv) ? [.commaSeparatedText, .plainText] : [])
        categoryRepository = categories
        accountRepository = accounts
        transactionRepository = transactions
        importRepository = imports
        self.categorizer = categorizer
    }

    /// Счета, в которые можно положить выписку: той же валюты, кроме наличных.
    var targetAccounts: [Account] {
        guard let currency = proposedAccount?.currency else { return [] }
        return accounts.filter { $0.kind != .cash && $0.currency == currency }
    }

    private var hasAccounts = false
    private var hasBatches = false
    private var acceptedOverlap: Set<UUID> = []

    /// У прежних импортов формат неизвестен. Поэтому предупреждаем о возможном
    /// пересечении и оставляем пользователю выбор, не объединяя разные счета.
    var overlaps: [ImportBatch] {
        guard let plan, plan.bank.hasOverlappingFormats, plan.hasChanges else { return [] }
        guard let period = Self.period(for: plan.statement) else { return [] }
        return ImportBatch.overlaps(in: batches, accounts: accounts, bankName: plan.bank.name,
                                    currency: plan.account.currency, period: period)
    }

    /// В отсутствие шапки обе даты нужны и в превью, и в сохранённой партии.
    /// Иначе одна покупка, проведённая позднее, даст непересекающиеся периоды.
    private static func period(for statement: ParsedStatement) -> DateInterval? {
        if let period = statement.period { return period }
        guard let date = statement.rows.first?.bookedAt else { return nil }
        var first = date
        var last = date
        for row in statement.rows {
            first = min(first, row.bookedAt, row.postedAt ?? row.bookedAt)
            last = max(last, row.bookedAt, row.postedAt ?? row.bookedAt)
        }
        return DateInterval(start: first, end: last)
    }

    /// Наблюдение не перезапускается при выборе пары: обе стороны остаются
    /// видимыми для отмены. Новый файл, счёт или состав строк требуют новой сверки.
    struct PostingQuery: Equatable {
        let batchID: UUID
        let accountID: Account.ID
        let incoming: [FinanceTransaction.ID]
        let usedPostingIDs: Set<FinanceTransaction.ID>
        let accounts: [UUID: Account.ID]
    }

    var postingQuery: PostingQuery? {
        guard phase == .preview, let plan, !plan.postingCandidates.isEmpty,
              target == (plan.isNewAccount ? .new : .existing(plan.account.id)) else { return nil }
        let matching = overlaps
        guard !matching.isEmpty else { return nil }
        return PostingQuery(
            batchID: plan.batchID, accountID: plan.account.id, incoming: plan.postingCandidates.map(\.id),
            usedPostingIDs: plan.snapshot.usedPostingIDs,
            accounts: Dictionary(uniqueKeysWithValues: matching.map { ($0.id, $0.accountID) })
        )
    }

    private var postingResult: (query: PostingQuery, matches: PostingMatches)?
    /// Строка выписки → уже учтённый платёж. Контракт и счёт не связываются по маске.
    private(set) var postingSelection: [FinanceTransaction.ID: FinanceTransaction.ID] = [:]

    var postingMatches: PostingMatches? {
        guard let postingResult, postingResult.query == postingQuery else { return nil }
        return postingResult.matches
    }

    var postingCounts: [UUID: Int] { postingMatches?.counts ?? [:] }

    /// Отображаем все подходящие платежи, которые не зачтены в текущем файле.
    /// Изменение истории после выбора не должно перенести решение на другую покупку.
    func observePostingMatches() async {
        guard let key = postingQuery, let plan else { return }
        let query = TransactionQuery.postings(in: Set(key.accounts.keys))
        do {
            for try await saved in transactionRepository.observeTransactions(query) {
                guard !Task.isCancelled, key == postingQuery else { return }
                let matches = await Task.detached(priority: .userInitiated) {
                    PostingMatches(
                        incoming: plan.postingCandidates, saved: saved, accounts: key.accounts,
                        target: plan.isNewAccount ? nil : plan.account.id, statementFingerprints: plan.statementFingerprints,
                        usedPostingIDs: key.usedPostingIDs
                    )
                }.value
                guard !Task.isCancelled, key == postingQuery else { return }
                if postingMatches?.reviewed == matches.reviewed { continue }
                if !postingSelection.isEmpty || overlapAccepted {
                    invalidatePreview()
                    return
                }
                postingResult = (key, matches)
            }
        } catch {
            guard !Task.isCancelled, key == postingQuery else { return }
            invalidatePreview()
            phase = .failed(Self.message(for: error, during: .comparePostings))
        }
    }

    /// Ручной выбор одной пары, включая неоднозначные группы. Повторно
    /// использовать одну сохранённую операцию для двух новых строк нельзя.
    func setPosting(_ incoming: FinanceTransaction.ID, matching saved: FinanceTransaction.ID?, reviewID: UUID) async {
        guard !isPlanning, let review = postingMatches, review.id == reviewID,
              let group = review.groups.first(where: { $0.incoming.contains { $0.id == incoming } }),
              postingSelection[incoming] != saved else { return }
        if let saved {
            guard group.saved.contains(where: { $0.id == saved }), !postingSelection.values.contains(saved) else { return }
        }
        postingSelection[incoming] = saved
        acceptedOverlap = []
        await replan()
    }

    /// После подтверждения в диалоге отмечаем только группы «один к одному».
    /// Уже разобранные вручную группы сохраняются. Сброс возвращает все строки.
    func setAllSinglePostings(_ skip: Bool, reviewID: UUID) async {
        guard !isPlanning, let review = postingMatches, review.id == reviewID else { return }
        if skip {
            for group in review.groups where group.isSinglePair {
                postingSelection[group.incoming[0].id] = group.saved[0].id
            }
        } else {
            postingSelection.removeAll()
        }
        acceptedOverlap = []
        await replan()
    }

    /// При частичном пересечении начальный остаток может относиться к другому
    /// периоду. По умолчанию сохраняем прежний, замену включают явно.
    func setOpeningBalanceFromStatement(_ enabled: Bool) {
        guard phase == .preview, !isPlanning, var plan, plan.proposedOpeningBalance != nil else { return }
        plan.useProposedOpeningBalance(enabled)
        acceptedOverlap = []
        self.plan = plan
    }

    /// Тот же файл уже был явно направлен на этот счёт, даже если его маска отличалась.
    /// Это решение относится к содержимому файла, а не ко всем выпискам с такой маской.
    var previousFileAccount: Account? {
        guard bank?.hasOverlappingFormats == true, let fileHash,
              let previous = batches.first(where: { $0.fileHash == fileHash }) ?? alreadyImported,
              previous.bankName == bank?.name else { return nil }
        return targetAccounts.first { $0.id == previous.accountID }
    }

    /// Для точного файла сохраняем приоритет истории даже при несовпадении с новой подсказкой.
    /// Для разных форматов одинаковая исходная маска без сведений о её происхождении ненадёжна.
    private func initialTarget(for statement: ParsedStatement, bank: BankInfo) -> Target {
        if let previousFileAccount { return .existing(previousFileAccount.id) }
        guard statement.accountHint.source != nil else {
            let matched = ImportPlanner.matchAccount(for: statement.accountHint, bank: bank, among: targetAccounts)
            return matched.map { .existing($0.id) } ?? .new
        }
        guard let selection = accountSelection else { return matchingAccountIDs.isEmpty ? .new : .choose }
        if let hint = selection.hint {
            return selection.candidates.count == 1 ? .existing(hint.accountID) : .choose
        }
        let digits = selection.key.digits
        let matches = selection.candidates.filter { $0.maskedNumber == digits || $0.maskedNumber == "•• \(digits)" }
        if matches.count == 1, let match = matches.first, selection.originals.contains(match.id) {
            return .existing(match.id)
        }
        return matches.isEmpty && selection.candidates.count < 2 ? .new : .choose
    }

    /// Показываем только живой счёт, который пользователь действительно просил запомнить.
    var suggestedAccount: Account? {
        guard let selection = accountSelection, let hint = selection.hint else { return nil }
        return targetAccounts.first { $0.id == hint.accountID && selection.key.accepts($0) }
    }

    /// Ручной импорт на счёт без известного банка остаётся доступен, постоянная связь — нет.
    var canRememberAccount: Bool {
        guard let selection = accountSelection, let plan, plan.hasChanges, target != .choose,
              selection.key.accepts(plan.account), selection.hint?.accountID != plan.account.id else { return false }
        return previousFileAccount == nil || previousFileAccount?.id == plan.account.id
    }

    /// Запоздалое нажатие из предыдущего превью не должно запомнить другой счёт.
    func setRememberAccount(_ enabled: Bool, for id: Account.ID) {
        guard phase == .preview, !isPlanning, plan?.account.id == id, canRememberAccount else { return }
        rememberAccount = enabled
    }

    /// После отдельного подтверждения забываем связь без импорта. Выбранный в открытом
    /// превью получатель и решения о платежах сохраняются до отмены или смены счёта.
    func forgetAccountHint(_ shown: ImportAccountSelection) async {
        guard phase == .preview, !isPlanning, shown == accountSelection, shown.hint != nil else { return }
        let request = batchID
        phase = .working
        do {
            try await importRepository.forgetAccountHint(shown)
            guard request == batchID else { return }
            accountSelection?.hint = nil
            rememberAccount = false
            phase = .preview
        } catch {
            guard request == batchID else { return }
            if error as? ImportCommitError == .stalePreview {
                invalidatePreview()
            } else {
                phase = .preview
                errorMessage = Self.message(for: error, during: .forgetHint)
            }
        }
    }

    /// Подтверждение относится к текущему набору партий и к текущему итогу.
    /// Пока сверка не закончена, дать согласие заранее нельзя.
    var overlapAccepted: Bool {
        get { !acceptedOverlap.isEmpty && acceptedOverlap == Set(overlaps.map(\.id)) }
        set {
            guard !isPlanning, postingQuery == nil || postingMatches != nil else { return }
            acceptedOverlap = newValue ? Set(overlaps.map(\.id)) : []
        }
    }

    /// Пустая выборка и ещё не загруженные совпадения — разные состояния.
    /// Даже после явного выбора пар итог нужно подтвердить для текущего счёта.
    var overlapBlocksImport: Bool {
        if target == .choose { return true }
        guard plan?.bank.hasOverlappingFormats == true else { return false }
        if let previousFileAccount, target != .existing(previousFileAccount.id) { return true }
        return !hasAccounts || !hasBatches || (!overlaps.isEmpty && !overlapAccepted)
            || (postingQuery != nil && postingMatches == nil)
            || (!postingSelection.isEmpty && postingMatches == nil)
    }

    /// Откат партии или удаление счёта не должны превращать уже выбранные
    /// пропуски в обычный импорт без предупреждения.
    private func checkPostingSelection() {
        if phase == .preview, !postingSelection.isEmpty, postingMatches == nil { invalidatePreview() }
    }

    /// Изменение состава пересекающихся партий требует новой сверки.
    func observeBatches() async {
        do {
            for try await items in importRepository.observeBatches() {
                batches = items
                hasBatches = true
                checkPostingSelection()
            }
        } catch {
            errorMessage = Self.message(for: error, during: .history)
        }
    }

    /// Откат импорта целиком (см. `ImportRepository.rollback`). Операциям других выписок, с которых
    /// снят перевод, категория проставляется заново по правилам: при связи она была стёрта.
    /// - Parameter deleteAccount: удалить и счёт, созданный этим импортом.
    func rollback(_ batch: ImportBatch, deleteAccount: Bool = false) async {
        var action = Action.rollback
        do {
            let released = try await importRepository.rollback(batch.id)
            action = .restoreCategories
            let categorized = try await categorizer.categorize(released)
            let changed = zip(released, categorized).filter { $0.categoryID != $1.categoryID }.map(\.1)
            if !changed.isEmpty {
                try await transactionRepository.save(changed)
            }
            if deleteAccount {
                action = .deleteAccount
                try await accountRepository.delete(batch.accountID)
            }
        } catch {
            errorMessage = Self.message(for: error, during: action)
        }
    }

    /// Счёт можно удалить вместе с откатом, только если его создал этот импорт и в нём нет других
    /// операций: ни других импортов, ни добавленных вручную. Иначе удаление счёта унесло бы и их.
    func canDeleteAccount(with batch: ImportBatch) async -> Bool {
        guard batch.createdAccount,
              !batches.contains(where: { $0.id != batch.id && $0.accountID == batch.accountID })
        else { return false }
        do {
            let operations = try await transactionRepository.transactions(TransactionQuery(accountID: batch.accountID))
            return operations.allSatisfy { $0.importBatchID == batch.id }
        } catch {
            return false
        }
    }

    /// Сохранённое имя счёта принадлежит пользователю. Пока счета загружаются,
    /// для известных банков переводим только запасную подпись из реестра.
    func accountName(for batch: ImportBatch) -> String {
        accounts.first { $0.id == batch.accountID }?.name
            ?? registry.parsers.first { $0.bank.name == batch.bankName }?.bank.displayName
            ?? batch.bankName
    }

    /// После удаления счёта или смены его валюты прежние пары могут быть недоступны.
    func observeAccounts() async {
        do {
            for try await items in accountRepository.observeAccounts() {
                accounts = items
                hasAccounts = true
                checkPostingSelection()
            }
        } catch {
            phase = .failed(Self.message(for: error, during: .accounts))
        }
    }

    // MARK: - Шаги

    enum FileSource: Sendable {
        case picker
        case openIn
    }

    /// Разрешаем удаление только в двух системных каталогах внутри контейнера приложения.
    /// Путь к самому Inbox не разрешаем через симлинк — он может указывать наружу.
    struct Inbox: Sendable {
        var documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        var temporary = FileManager.default.temporaryDirectory
        var bundleID = Bundle.main.bundleIdentifier

        func containsCopy(_ url: URL) -> Bool {
            guard url.isFileURL,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink == false else { return false }
            let folder = url.deletingLastPathComponent().resolvingSymlinksInPath().path
            if let documents,
               folder == documents.resolvingSymlinksInPath().appendingPathComponent("Inbox").path {
                return true
            }
            guard let bundleID, !bundleID.isEmpty else { return false }
            return folder == temporary.resolvingSymlinksInPath().appendingPathComponent(bundleID + "-Inbox").path
        }
    }

    /// Результат чтения файла или его истории может прийти уже после отмены и выбора нового файла.
    func open(_ url: URL, source: FileSource = .picker, inbox: Inbox = Inbox()) async {
        reset()
        let request = batchID
        phase = .working
        fileName = url.lastPathComponent
        do {
            let name = fileName
            let (document, hash) = try await Task.detached(priority: .userInitiated) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: url)
                if source == .openIn, inbox.containsCopy(url) {
                    try? FileManager.default.removeItem(at: url)
                }
                return (try Self.readDocument(data, fileName: name), Self.fileHash(data))
            }.value
            guard request == batchID else { return }
            // Точный повтор имеет приоритет над предположением по сокращённому номеру.
            let previous = try await importRepository.batch(fileHash: hash)
            guard request == batchID else { return }
            self.document = document
            fileHash = hash
            alreadyImported = previous
            if let parser = registry.bestMatch(for: document) {
                await parse(with: parser)
            } else {
                bankOptions = registry.parsers
                    .filter { $0.formats.contains(document.format) }
                    .map(BankOption.init)
                phase = bankOptions.isEmpty
                    ? .failed(String(localized: "Банк этой выписки пока не поддерживается."))
                    : .choosingBank
            }
        } catch {
            guard request == batchID else { return }
            phase = .failed(Self.message(for: error, during: .readFile))
        }
    }

    func choose(_ option: BankOption) async {
        phase = .working
        await parse(with: option.parser)
    }

    /// Смена получателя отменяет и сверку, и согласие запомнить прежний счёт.
    func setTarget(_ target: Target) async {
        guard phase == .preview, target != .choose, target != self.target else { return }
        rememberAccount = false
        postingResult = nil
        postingSelection = [:]
        acceptedOverlap = []
        self.target = target
        await replan()
    }

    /// Категорию могли скрыть или удалить на вкладке настроек, пока открыто превью.
    /// При изменении списка пересчитываем и подсказки правил, и ручные назначения.
    func observePreviewCategories() async {
        do {
            for try await items in categoryRepository.observeCategories() {
                guard phase == .preview, !Task.isCancelled else { return }
                if items != categories.all { await replan() }
            }
        } catch {
            errorMessage = Self.message(for: error, during: .categories)
        }
    }

    func setCategory(_ categoryID: FinanceCategory.ID?, for id: FinanceTransaction.ID) {
        guard phase == .preview, !isPlanning, var plan,
              let index = plan.newTransactions.firstIndex(where: { $0.id == id })
        else { return }
        let edit = PreviewCategoryEdit(categoryID: categoryID, originalHold: plan.replacedHoldByTransactionID[id])
        guard edit.apply(to: &plan.newTransactions[index], categories: categories) else { return }
        categoryEdits[id] = edit
        self.plan = plan
    }

    func setIncluded(_ included: Bool, link: ImportLink) async {
        if included { excluded.remove(link.id) } else { excluded.insert(link.id) }
        await replan()
    }

    /// Фиксируем именно показанные платежи до смены фазы и остановки наблюдения.
    /// В том числе разрешена партия только с решениями, без движения денег.
    /// Согласие запомнить счёт передаётся явно вместе со снимком из превью.
    func confirm() async {
        guard phase == .preview, let plan, plan.hasChanges, !isPlanning, !overlapBlocksImport else { return }
        var snapshot = plan.snapshot
        guard !rememberAccount || canRememberAccount else { invalidatePreview(); return }
        snapshot.accountSelection = accountSelection
        snapshot.rememberAccount = rememberAccount
        if plan.bank.hasOverlappingFormats {
            snapshot.acceptedOverlap = Set(overlaps.map(\.id))
            snapshot.reviewedPostings = postingMatches?.reviewed
            for row in plan.excludedPostings {
                guard let id = postingSelection[row.id] else {
                    invalidatePreview()
                    return
                }
                snapshot.excludedPostings[id] = row
            }
            guard snapshot.excludedPostings.count == postingSelection.count else {
                invalidatePreview()
                return
            }
        }
        phase = .working
        let batch = ImportBatch(
            id: plan.batchID,
            accountID: plan.account.id,
            bankName: plan.bank.name,
            fileName: fileName,
            fileHash: fileHash,
            period: Self.period(for: plan.statement),
            transactionCount: plan.newTransactions.count,
            duplicateCount: plan.duplicates + plan.excludedPostings.count,
            previousOpeningBalanceMinor: plan.previousOpeningBalance?.minorUnits,
            appliedOpeningBalanceMinor: plan.updatesOpeningBalance ? plan.account.openingBalance.minorUnits : nil,
            createdAccount: plan.isNewAccount
        )
        do {
            try await importRepository.commitImport(
                batch: batch,
                accounts: plan.accountsToSave,
                transactions: plan.transactionsToSave,
                links: plan.transferLinks,
                supersededHolds: plan.supersededHolds,
                snapshot: snapshot
            )
            phase = .done(imported: plan.newTransactions.count)
        } catch ImportCommitError.stalePreview {
            invalidatePreview()
        } catch ImportCommitError.categoryDeleted {
            // Для повторной сверки пар нужен тот же снимок, что и в исходном превью.
            phase = .preview
            acceptedOverlap = []
            await replan()
            if phase == .preview {
                errorMessage = Self.message(for: ImportCommitError.categoryDeleted, during: .commit)
            }
        } catch {
            phase = .failed(Self.message(for: error, during: .commit))
        }
    }

    /// Закрытие превью сбрасывает согласие на запоминание и решения о платежах.
    /// Отдельно подтверждённое удаление подсказки уже завершено и не отменяется.
    func reset() {
        postingResult = nil
        postingSelection = [:]
        acceptedOverlap = []
        phase = .idle
        document = nil
        statement = nil
        bank = nil
        plan = nil
        proposedAccount = nil
        bankOptions = []
        excluded = []
        categoryEdits = [:]
        target = .new
        accountSelection = nil
        rememberAccount = false
        fileHash = nil
        alreadyImported = nil
        batchID = UUID()
        generation += 1
        isPlanning = false
    }

    // MARK: - Внутреннее

    /// При точном повторе файла приоритет у прошлого выбора пользователя.
    /// Для форматов с разными масками читаем подсказку до первого расчёта превью.
    private func parse(with parser: any StatementParser) async {
        guard let document else { return }
        let request = batchID
        var action = Action.parse
        do {
            let statement = try await Task.detached(priority: .userInitiated) {
                try parser.parse(document)
            }.value
            guard request == batchID else { return }
            guard !statement.rows.isEmpty else {
                let message = statement.warnings.isEmpty
                    ? String(localized: "В выписке нет операций.")
                    : String(localized: "Нет операций для импорта.")
                phase = .failed(message, warnings: statement.warnings)
                return
            }
            action = .preview
            // При открытии файла извне начальная подписка экрана иногда приходит позже парсера.
            // Нельзя принимать ещё не загруженный список за отсутствие знакомого счёта.
            if statement.accountHint.source != nil, !hasAccounts {
                var stream = accountRepository.observeAccounts().makeAsyncIterator()
                guard let initial = try await stream.next() else { throw ImportCommitError.stalePreview }
                guard request == batchID else { return }
                if !hasAccounts {
                    accounts = initial
                    hasAccounts = true
                }
            }
            if let key = statement.accountKey(for: parser.bank) {
                let selection = try await importRepository.accountSelection(for: key)
                guard request == batchID else { return }
                accountSelection = selection
            }
            self.statement = statement
            bank = parser.bank
            let proposed = ImportPlanner.proposedAccount(for: statement, bank: parser.bank)
            proposedAccount = proposed
            initialAccountIDs = matchingAccountIDs
            target = initialTarget(for: statement, bank: parser.bank)
            await replan()
        } catch {
            guard request == batchID else { return }
            phase = .failed(Self.message(for: error, during: action))
        }
    }

    /// Не даём уже запущенному пересчёту вернуть на экран устаревшие данные.
    private func invalidatePreview() {
        generation += 1
        isPlanning = false
        acceptedOverlap = []
        plan = nil
        phase = .failed(Self.message(for: ImportCommitError.stalePreview))
    }

    /// Пересчёт превью. Если за время запросов к базе пользователь снова что-то переключил,
    /// результат устарел и отбрасывается: применяется только последний пересчёт.
    private func replan() async {
        guard let statement, let bank, let proposedAccount else { return }
        generation += 1
        let current = generation
        isPlanning = true
        defer { if current == generation { isPlanning = false } }
        // Во время запросов к базе поток observeAccounts может принести новый счёт.
        // В план передаём тот же список, который проверили до первого await.
        let previewAccounts = accounts
        let account: Account
        let isNew: Bool
        switch target {
        case .choose, .new:
            guard matchingAccountIDs == initialAccountIDs else {
                invalidatePreview()
                return
            }
            account = proposedAccount
            isNew = true
        case let .existing(id):
            guard let existing = targetAccounts.first(where: { $0.id == id }) else {
                invalidatePreview()
                return
            }
            // Сравниваем с исходным счётом: в plan.account уже может быть остаток из выписки.
            if let original = plan?.snapshot.account, original.id == id, original != existing {
                invalidatePreview()
                return
            }
            account = existing
            isNew = false
        }
        do {
            let fingerprints = isNew ? ImportFingerprints() : try await transactionRepository.importFingerprints(accountID: account.id)
            let earliest = isNew ? nil : try await transactionRepository.earliestBookedAt(accountID: account.id)
            let dates = statement.rows.map(\.bookedAt)
            let window = TransferMatcher.defaultWindow
            let deletedAccounts = try await accountRepository.deletedAccountIDs()
            var recent: [FinanceTransaction] = []
            var accountTransactions: [FinanceTransaction] = []
            if let first = dates.min(), let last = dates.max() {
                let interval = DateInterval(start: first.addingTimeInterval(-window), end: last.addingTimeInterval(window + 1))
                recent = try await transactionRepository.transactions(TransactionQuery(interval: interval))
                if !isNew {
                    // Холды счёта, которые выписка может провести или отменить, и уже проведённые операции.
                    let start = min(first, statement.period?.start ?? first).addingTimeInterval(-HoldMatcher.window)
                    let end = max(last, statement.period?.end ?? last).addingTimeInterval(HoldMatcher.window + 1)
                    accountTransactions = try await transactionRepository.transactions(
                        TransactionQuery(interval: DateInterval(start: start, end: end), accountID: account.id)
                    )
                }
            }
            var plan = ImportPlanner.plan(
                statement: statement,
                bank: bank,
                account: account,
                isNewAccount: isNew,
                existingFingerprints: fingerprints.exact,
                confirmedPostings: fingerprints.confirmed,
                existingAccounts: previewAccounts,
                earliestTransactionDate: earliest,
                deletedAccountIDs: deletedAccounts,
                recentTransactions: recent,
                accountTransactions: accountTransactions,
                walletName: String(localized: "Наличные"),
                excludedLinks: excluded,
                excludedPostingIDs: Set(postingSelection.keys),
                batchID: batchID
            )
            // Категории по правилам. Переводы не категоризуются; снятая в превью связь
            // снова делает операции расходом и доходом, и они получают категорию при пересчёте.
            plan.newTransactions = try await categorizer.categorize(plan.newTransactions)
            plan.walletTransactions = try await categorizer.categorize(plan.walletTransactions)
            let categories = PreviewCategories(try await categoryRepository.categories())
            guard current == generation else { return }
            // Пересчёт из-за изменения справочника не должен незаметно
            // заменить исходный снимок отменяемых или проводимых холдов.
            if let previous = self.plan, previous.batchID == plan.batchID, previous.account.id == plan.account.id,
               Set(previous.cancelledHolds) != Set(plan.cancelledHolds)
                   || previous.replacedHoldByTransactionID != plan.replacedHoldByTransactionID {
                invalidatePreview()
                return
            }
            // ID строки стабилен в пределах счёта. У перевода правка остаётся в памяти
            // на случай повторного снятия связи, но не попадает в план записи.
            let edits = categoryEdits
            if !edits.isEmpty {
                for index in plan.newTransactions.indices {
                    let id = plan.newTransactions[index].id
                    guard let edit = edits[id] else { continue }
                    // Свежий снимок при записи уже не обнаружит изменение холда до пересчёта.
                    guard edit.originalHold == plan.replacedHoldByTransactionID[id] else {
                        invalidatePreview()
                        return
                    }
                    edit.apply(to: &plan.newTransactions[index], categories: categories)
                }
            }
            // У ручной операции нет отпечатка. Если она сдвинула начало истории,
            // прежнее согласие на замену остатка или на пересечение больше не действует.
            if let before = self.plan, before.account.id == plan.account.id,
               before.snapshot.earliest != plan.snapshot.earliest,
               !postingSelection.isEmpty || !acceptedOverlap.isEmpty || before.updatesOpeningBalance {
                invalidatePreview()
                return
            }
            // Не подменяем снимок истории при смене связи или обновлении справочника.
            if !postingSelection.isEmpty {
                guard let before = self.plan, postingMatches != nil,
                      before.snapshot.fingerprints == plan.snapshot.fingerprints,
                      before.snapshot.confirmedPostings == plan.snapshot.confirmedPostings,
                      before.postingCandidates.map(\.id) == plan.postingCandidates.map(\.id),
                      Set(plan.excludedPostings.map(\.id)) == Set(postingSelection.keys)
                else { invalidatePreview(); return }
            }
            // Пересчёт категорий и переводов не отменяет отдельное согласие на остаток.
            if let before = self.plan, before.account.id == plan.account.id, before.updatesOpeningBalance,
               let proposed = before.proposedOpeningBalance, plan.proposedOpeningBalance == proposed,
               before.excludedPostings.map(\.id) == plan.excludedPostings.map(\.id) {
                plan.useProposedOpeningBalance(true)
            }
            self.categories = categories
            self.plan = plan
            phase = .preview
        } catch {
            guard current == generation else { return }
            phase = .failed(Self.message(for: error, during: .preview))
        }
    }

    /// SHA-256 файла в hex: по нему распознаётся повторная загрузка того же файла.
    nonisolated static func fileHash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Отличает ошибку чтения PDF от неподдерживаемого расширения и неверной кодировки CSV.
    nonisolated static func readDocument(_ data: Data, fileName: String) throws -> StatementDocument {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "pdf":
            return try PDFStatementReader.document(from: data, fileName: fileName)
        case "csv", "txt":
            guard let text = CSVReader.decode(data) else { throw ImportFileError.unreadable }
            return StatementDocument(fileName: fileName, format: .csv, content: .table(CSVReader.parse(text)))
        default:
            throw ImportFileError.unsupported
        }
    }

    /// Шаг нужен для понятной ошибки даже у хранилища или поставщика файлов,
    /// которые могут вернуть техническое описание с путём к файлу или текстом запроса.
    enum Action {
        case pickFile, readFile, parse, preview, commit, history, accounts, categories
        /// Ошибка чтения сохранённых платежей при проверке возможных повторов.
        case comparePostings
        /// Не удалось выполнить отдельную команду удаления подсказки.
        case forgetHint
        case rollback, restoreCategories, deleteAccount
    }

    /// Отмена системного диалога не является ошибкой и не сбрасывает предыдущий результат.
    func filePickerFailed(_ error: any Error) {
        guard !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled,
              (error as? URLError)?.code != .cancelled else { return }
        errorMessage = Self.message(for: error, during: .pickFile)
    }

    /// Отдельно переводим служебные причины и оставляем заголовки и значения банка дословными.
    /// При сохранении одинаково сообщаем о нехватке места в хранилище и файловой системе.
    /// Для неизвестной ошибки выводим шаг, на котором она произошла.
    static func message(for error: any Error, during action: Action = .readFile, bundle: Bundle = .main) -> String {
        switch error {
        case let failure as PDFStatementReader.Failure:
            return switch failure {
            case .unreadable: String(localized: "Не удалось открыть PDF.", bundle: bundle)
            case .locked: String(localized: "PDF защищён паролем. Выгрузите выписку без пароля.", bundle: bundle)
            case .noText: String(localized: "В PDF нет текста: похоже, это скан. Нужна выписка из приложения банка.", bundle: bundle)
            case .rotatedPage: String(localized: "В PDF есть повёрнутые страницы, такую выписку прочитать не получится.", bundle: bundle)
            }
        case let failure as ParseError:
            return switch failure {
            case .unsupportedFormat:
                String(localized: "Формат файла не подходит для этого банка.", bundle: bundle)
            case .missingTableHeader:
                String(localized: "Не удалось разобрать выписку: не найдено «Шапка таблицы».", bundle: bundle)
            case .missingTableColumns:
                String(localized: "Не удалось разобрать выписку: не найдено «Колонки таблицы».", bundle: bundle)
            case let .missingColumn(name):
                String(localized: "Не удалось разобрать выписку: не найдено «\(name)».", bundle: bundle)
            case let .invalidValue(line, field, value):
                String(localized: "Не удалось разобрать выписку: строка \(line), \(field) «\(value)».", bundle: bundle)
            }
        case ImportFileError.unsupported:
            return String(localized: "Формат файла не поддерживается.", bundle: bundle)
        case ImportFileError.unreadable:
            return String(localized: "Не удалось прочитать файл. Сохраните CSV в кодировке UTF-8 или Windows-1251.", bundle: bundle)
        case ImportCommitError.transactionChanged, ImportCommitError.stalePreview:
            return String(localized: "Операции изменились, пока шёл импорт. Выберите файл ещё раз.", bundle: bundle)
        case ImportCommitError.categoryDeleted:
            return String(localized: "Одну из категорий удалили. Проверьте операции и повторите импорт.", bundle: bundle)
        default:
            break
        }

        switch action {
        case .readFile, .pickFile:
            return switch (error as? CocoaError)?.code {
            case .fileNoSuchFile, .fileReadNoSuchFile:
                String(localized: "Файл выписки не найден. Выберите его ещё раз.", bundle: bundle)
            case .fileReadNoPermission:
                String(localized: "Нет доступа к выписке. Проверьте разрешения и выберите файл ещё раз.", bundle: bundle)
            case .fileReadCorruptFile:
                String(localized: "Файл повреждён. Выгрузите выписку заново.", bundle: bundle)
            default:
                action == .pickFile
                    ? String(localized: "Не удалось открыть файл. Выберите его ещё раз.", bundle: bundle)
                    : String(localized: "Не удалось прочитать файл.", bundle: bundle)
            }
        case .parse:
            return String(localized: "Не удалось разобрать выписку. Проверьте банк и формат файла.", bundle: bundle)
        case .forgetHint:
            return String(localized: "Не удалось забыть связь со счётом. Повторите попытку.", bundle: bundle)
        case .comparePostings:
            return String(localized: "Не удалось сверить платежи. Выберите файл ещё раз.", bundle: bundle)
        case .preview:
            return String(localized: "Не удалось подготовить импорт. Выберите файл ещё раз.", bundle: bundle)
        case .commit:
            if (error as? ImportCommitError) == .outOfSpace || (error as? CocoaError)?.code == .fileWriteOutOfSpace {
                return String(localized: "Не хватает места для импорта. Освободите место и повторите попытку.", bundle: bundle)
            }
            return String(localized: "Не удалось сохранить операции из выписки. Повторите импорт.", bundle: bundle)
        case .history:
            return String(localized: "Не удалось загрузить историю импорта.", bundle: bundle)
        case .accounts:
            return String(localized: "Не удалось загрузить счета.", bundle: bundle)
        case .categories:
            return String(localized: "Не удалось загрузить категории.", bundle: bundle)
        case .rollback:
            return String(localized: "Не удалось отменить импорт.", bundle: bundle)
        case .restoreCategories:
            return String(localized: "Импорт отменён, но не удалось восстановить категории связанных операций.", bundle: bundle)
        case .deleteAccount:
            return String(localized: "Импорт отменён, но не удалось удалить счёт.", bundle: bundle)
        }
    }
}

/// Ошибки формата и декодирования файла до выбора банковского парсера.
enum ImportFileError: Error {
    /// Расширение файла не поддерживается.
    case unsupported
    /// Табличный файл не удалось декодировать ни в UTF-8, ни в Windows-1251.
    case unreadable
}
