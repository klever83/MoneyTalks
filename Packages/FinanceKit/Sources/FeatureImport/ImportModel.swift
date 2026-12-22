import CryptoKit
import Domain
import Foundation
import StatementImport
import Synchronization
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

    /// При неоднозначной маске или недоступном прежнем счёте ждём явного выбора.
    /// Создание нового счёта в этом случае тоже требует выбора в списке.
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
    /// Проверка при возврате на вкладку не отменяет параллельный пересчёт категорий.
    private var accountCheck: UUID?
    /// При чтении, сверке подсказки или пересчёте прежний план подтверждать нельзя.
    var isPlanning: Bool { work != nil || accountCheck != nil }
    /// Прошлые импорты, новые сверху: их можно откатить.
    private(set) var batches: [ImportBatch] = []
    /// Для предупреждения показываем только последнюю видимую партию файла.
    var alreadyImported: ImportBatch? { fileSnapshot?.latest }
    var errorMessage: String?
    /// Один снимок на всё превью, включая ручную смену счёта и повторные расчёты.
    private var fileSnapshot: ImportFileSnapshot?
    /// До видимого результата или явного сброса запрос остаётся в голове очереди.
    private var currentFile: (source: FileSource, revoked: () -> Bool, finish: () -> Void)?
    /// Отзыв действует сразу, даже если задача сброса ещё не получила главный актор.
    /// После показа запрос завершён, переход на другую вкладку сохраняет черновик.
    private var fileRevoked: Bool { currentFile?.revoked() == true }
    /// При ошибке чтения можно закрыть запрос, даже если больше нет файлов.
    var hasIncomingRequest: Bool { currentFile?.source == .openIn }

    /// Повторный допуск после прерывания должен сработать даже при прежнем URL.
    var idleID: UUID? { phase == .idle ? batchID : nil }

    /// Идентификатор связывает появление результата на экране с конкретным открытием.
    /// При ошибке сохраняем копию до явного закрытия, как и при неудачном чтении.
    var resultID: UUID? {
        guard currentFile != nil, !fileRevoked else { return nil }
        switch phase {
        case .preview, .choosingBank, .done: return batchID
        case .idle, .working, .failed: return nil
        }
    }

    /// Позднее появление старого превью не подтверждает показ следующей выписки.
    func didPresent(_ id: UUID, visible: Bool) {
        guard visible, session.canWrite, resultID == id else { return }
        finishIncoming()
    }

    /// Только текущая задача вправе менять превью. При её замене наблюдатель
    /// наследует признак того, что показанный план можно оставить после отмены.
    private var work: (id: UUID, keepPreviewOnCancel: Bool, cancel: () -> Void)?
    /// После отката сохраняем правки и ждём первого обновлённого превью этой партии.
    /// При его публикации показываем предупреждение и снимаем блокировку записи.
    private var pendingReview: ImportCommitError?
    private var document: StatementDocument?
    private var statement: ParsedStatement?
    private var bank: BankInfo?
    /// Сохраняем обе стороны явного решения. Повторное включение допустимо лишь
    /// для той же пары. После её публикации дальнейший подбор проверяет снимок.
    private var transferSelection = PreviewTransferSelection()
    private var holdDecisions: [FinanceTransaction.ID: HoldDecision] = [:]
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
    /// Старый экран после замены базы не может подтвердить импорт или забрать файл из очереди.
    private var session: DatabaseSession { importRepository.session }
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

    /// Действующие безналичные счета в валюте выписки, включая созданные вручную.
    var targetAccounts: [Account] {
        guard let currency = proposedAccount?.currency else { return [] }
        return accounts.filter { $0.deletedAt == nil && $0.kind != .cash && $0.currency == currency }
    }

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
    /// При остановке наблюдения отменяется и дочерняя задача сверки.
    func observePostingMatches() async {
        guard let key = postingQuery, let plan else { return }
        let query = TransactionQuery.postings(in: Set(key.accounts.keys))
        do {
            for try await saved in transactionRepository.observeTransactions(query) {
                guard !Task.isCancelled, key == postingQuery else { return }
                async let comparison = PostingMatches(
                    incoming: plan.postingCandidates, saved: saved, accounts: key.accounts,
                    target: plan.isNewAccount ? nil : plan.account.id, statementFingerprints: plan.statementFingerprints,
                    usedPostingIDs: key.usedPostingIDs, checkCancellation: Task.checkCancellation
                )
                let matches = try await comparison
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

    /// Отдельный ответ по одному списанию. Выбор холда заменяет только эту
    /// блокировку. Отмена не помечает ни один платёж как уже обработанный.
    /// Возврат на прежний счёт не восстанавливает старые ответы.
    func chooseHold(_ posting: FinanceTransaction.ID, decision: HoldDecision?, reviewID: UUID) async {
        guard phase == .preview, !isPlanning, !Task.isCancelled, session.canWrite, !fileRevoked,
              let plan, plan.batchID == batchID, target == .existing(plan.account.id),
              let review = plan.holdReview, review.id == reviewID, review.choices == holdDecisions,
              review.rows.contains(where: { $0.id == posting }), review.choices[posting] != decision else { return }
        if case let .same(id) = decision {
            guard review.canUse(hold: id, for: posting) else { return }
        }
        holdDecisions[posting] = decision
        // Ручное исправление относится к прежней версии платежа. Не переносим
        // его на другой холд и не возвращаем после отмены выбора.
        categoryEdits[posting] = nil
        transferSelection.forget(posting)
        postingSelection[posting] = nil
        acceptedOverlap = []
        await replan()
    }

    /// Ручной выбор одной пары, включая неоднозначные группы. Повторно
    /// использовать одну сохранённую операцию для двух новых строк нельзя.
    func setPosting(_ incoming: FinanceTransaction.ID, matching saved: FinanceTransaction.ID?, reviewID: UUID) async {
        guard !Task.isCancelled, !isPlanning, let review = postingMatches, review.id == reviewID,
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
        guard !Task.isCancelled, !isPlanning, let review = postingMatches, review.id == reviewID else { return }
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

    /// Отдельное согласие на замену остатка в текущем превью. При полном повторе
    /// выключенный переключатель блокирует запись, при частичном сохраняет прежнюю сумму.
    func setOpeningBalanceFromStatement(_ enabled: Bool) {
        guard phase == .preview, !isPlanning, var plan, plan.proposedOpeningBalance != nil else { return }
        plan.useProposedOpeningBalance(enabled)
        acceptedOverlap = []
        self.plan = plan
    }

    /// Для любого банка берём последнюю действующую партию по хешу файла.
    /// Удалённые счета и откаты исключает репозиторий. Список на экране может
    /// запаздывать, поэтому он не подменяет результат чтения при открытии файла.
    var previousFileAccount: Account? {
        guard let previous = alreadyImported, previous.bankName == bank?.name else { return nil }
        return targetAccounts.first { $0.id == previous.accountID }
    }

    /// Для точного файла сохраняем приоритет истории даже при несовпадении с новой подсказкой.
    /// Для разных форматов одинаковая исходная маска без сведений о её происхождении ненадёжна.
    private func initialTarget(for statement: ParsedStatement, bank: BankInfo) -> Target {
        if let previousFileAccount { return .existing(previousFileAccount.id) }
        if alreadyImported != nil { return .choose }
        guard statement.accountHint.source != nil else {
            let matches = ImportPlanner.matchingAccounts(for: statement.accountHint, bank: bank, among: targetAccounts)
            guard let only = matches.first else { return .new }
            return matches.count == 1 ? .existing(only.id) : .choose
        }
        // Даже первый счёт для выписки без надёжной маски создаём только по выбору пользователя.
        guard let selection = accountSelection else { return .choose }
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

    /// При возврате на вкладку проверяем и скрытые изменения истории точного файла.
    /// Пропавшая из списка партия могла быть добавлена и отменена за время отсутствия.
    /// Сохраняем ручной выбор и согласие, пока исходные данные прежние. Если данные изменились,
    /// не подставляем другой счёт под уже просмотренные операции. Восстановление категорий
    /// и сверка платежей могут выполняться одновременно с этой проверкой.
    func checkAccountSelection(for batch: UUID) async {
        guard phase == .preview, batchID == batch, !Task.isCancelled, let fileSnapshot else { return }
        let check = UUID()
        accountCheck = check
        defer { if accountCheck == check { accountCheck = nil } }
        do {
            if let shown = accountSelection {
                let current = try await importRepository.accountSelection(for: shown.key)
                guard phase == .preview, accountCheck == check, !Task.isCancelled else { return }
                guard current == shown else { invalidatePreview(); return }
            }
            let current = try await importRepository.fileSnapshot(fileHash: fileSnapshot.fileHash)
            guard phase == .preview, accountCheck == check, !Task.isCancelled else { return }
            if current != fileSnapshot { invalidatePreview() }
        } catch {
            guard phase == .preview, accountCheck == check, !Task.isCancelled else { return }
            invalidatePreview()
            phase = .failed(Self.message(for: error, during: .preview))
        }
    }

    /// Показываем только живой счёт, который пользователь действительно просил запомнить.
    var suggestedAccount: Account? {
        guard let selection = accountSelection, let hint = selection.hint else { return nil }
        return targetAccounts.first { $0.id == hint.accountID && selection.key.accepts($0) }
    }

    /// Ручной импорт на счёт без известного банка остаётся доступен, постоянная связь — нет.
    var canRememberAccount: Bool {
        guard session.canWrite, !fileRevoked, let selection = accountSelection,
              let plan, plan.hasChanges, target != .choose,
              selection.key.accepts(plan.account), selection.hint?.accountID != plan.account.id else { return false }
        return previousFileAccount == nil || previousFileAccount?.id == plan.account.id
    }

    /// Меняем согласие только для партии и получателя, показанных при создании переключателя.
    /// Запоздалый вызов из другого превью не может дать или отозвать согласие даже для того же счёта.
    func setRememberAccount(_ enabled: Bool, for id: Account.ID, batchID expectedBatchID: UUID) {
        guard phase == .preview, !isPlanning, expectedBatchID == batchID,
              plan?.account.id == id, canRememberAccount else { return }
        rememberAccount = enabled
    }

    /// После отдельного подтверждения забываем связь без импорта. Выбранный в открытом
    /// превью получатель и решения о платежах сохраняются до отмены или смены счёта.
    /// Команда из закрытого диалога не может удалить связь в новом превью с той же маской.
    /// До возврата в превью сверяем периоды с поступившей за время записи историей.
    /// При пересечении нужно отдельное согласие на остаток даже после ошибки удаления.
    func forgetAccountHint(_ shown: ImportAccountSelection, for request: UUID) async {
        guard phase == .preview, !Task.isCancelled, !isPlanning, !fileRevoked, request == batchID,
              shown == accountSelection, shown.hint != nil, session.beginWrite() else { return }
        defer { session.endWrite() }
        phase = .working
        do {
            try await importRepository.forgetAccountHint(shown)
            guard request == batchID else { return }
            accountSelection?.hint = nil
            rememberAccount = false
        } catch {
            guard request == batchID else { return }
            if error as? ImportCommitError == .stalePreview {
                invalidatePreview()
                return
            }
            errorMessage = Self.message(for: error, during: .forgetHint)
        }
        checkOpeningBalanceOverlap()
        phase = .preview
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

    /// Не даём записать точный повтор на другой счёт ни в одном банке.
    /// Для пересекающихся форматов дополнительно ждём сверки и подтверждения пар.
    var overlapBlocksImport: Bool {
        if target == .choose { return true }
        if let previousFileAccount, target != .existing(previousFileAccount.id) { return true }
        guard plan?.bank.hasOverlappingFormats == true else { return false }
        return !hasBatches || (!overlaps.isEmpty && !overlapAccepted)
            || (postingQuery != nil && postingMatches == nil)
            || (!postingSelection.isEmpty && postingMatches == nil)
    }

    /// Откат партии или удаление счёта не должны превращать уже выбранные
    /// пропуски в обычный импорт без предупреждения.
    private func checkPostingSelection() {
        if phase == .preview, !postingSelection.isEmpty, postingMatches == nil { invalidatePreview() }
    }

    /// В начале периода банка может не быть операций. Если выписки одного
    /// счёта пересекаются только в эти дни, по дате первого проведения это
    /// не видно. Проверяем и при построении плана, и при поздней доставке партий.
    private func checkOpeningBalanceOverlap() {
        guard let plan, plan.bank.usesPostingDatesForBalance, plan.updatesOpeningBalance,
              plan.proposedOpeningBalance == nil, overlaps.contains(where: { $0.accountID == plan.account.id })
        else { return }
        self.plan?.requireOpeningBalanceConsent()
    }

    /// Изменение состава пересекающихся партий требует новой сверки остатка и повторов.
    func observeBatches() async {
        do {
            for try await items in importRepository.observeBatches() {
                guard !Task.isCancelled else { return }
                batches = items
                hasBatches = true
                if phase == .preview { checkOpeningBalanceOverlap() }
                checkPostingSelection()
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = Self.message(for: error, during: .history)
        }
    }

    /// Откатываем партию и заново подбираем категории для освободившихся
    /// сторон переводов из других выписок. Заполняем лишь пустую категорию,
    /// сохраняя ответы и заметки, изменённые за время пересчёта.
    /// Замена базы недоступна до завершения пересчёта и удаления счёта.
    /// - Parameter deleteAccount: удалить и счёт, созданный этим импортом.
    func rollback(_ batch: ImportBatch, deleteAccount: Bool = false) async {
        guard !Task.isCancelled, session.beginWrite() else { return }
        defer { session.endWrite() }
        var action = Action.rollback
        do {
            let released = try await importRepository.rollback(batch.id)
            action = .restoreCategories
            let categorized = try await categorizer.categorize(released)
            let changed = zip(released, categorized).filter { $0.categoryID != $1.categoryID }.map(\.1)
            if !changed.isEmpty {
                _ = try await transactionRepository.fillCategories(changed)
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
    /// При возврате на вкладку проверяем и выбранный вручную счёт без банка —
    /// он не входит в число получателей постоянной подсказки.
    func observeAccounts() async {
        do {
            for try await items in accountRepository.observeAccounts() {
                guard !Task.isCancelled else { return }
                accounts = items
                if phase == .preview, statement?.accountHint.source != nil || alreadyImported != nil,
                   let original = plan?.snapshot.account, target == .existing(original.id), !items.contains(original) {
                    invalidatePreview()
                }
                checkPostingSelection()
            }
        } catch {
            guard !Task.isCancelled else { return }
            cancelWork()
            phase = .failed(Self.message(for: error, during: .accounts))
        }
    }

    // MARK: - Шаги

    /// Ручной выбор не даёт права удалять файл, даже если он находится в Inbox.
    enum FileSource: Sendable {
        case picker
        case openIn
    }

    /// Ручной выбор заменяет прежнюю работу. Запрос из «Файлов» ждёт свободного экрана.
    /// URL не определяет содержимое. Отпечаток вычисляется из тех же байтов, что идут в превью.
    /// До выбора банка и получателя фиксируем полную историю файла, включая отменённые партии.
    /// При потере доступа отзываем разрешение без ожидания файловой операции.
    /// До показа отменяем и поиск подсказки, и готовое превью. При новой попытке
    /// заново читаем снимок файла и связь. Ошибка отозванного чтения не снимает запрос.
    /// - Parameter canRead: проверяет активную вкладку, блокировку и готовность базы.
    /// - Parameter onFinish: снимает только показанный или явно отменённый запрос.
    func open(
        _ url: URL, source: FileSource = .picker, inbox: StatementInbox = .app,
        canRead: @escaping @MainActor @Sendable () -> Bool = { true },
        onFinish: @escaping @MainActor () -> Void = {}
    ) async {
        guard !Task.isCancelled, source == .picker || phase == .idle else { return }
        // Начало восстановления останавливает файловый ввод. Если проверку копии
        // отменят, уже рассчитанный план в прежнем сеансе остаётся действительным.
        let access = Atomic(true)
        guard withObservationTracking({ session.canWrite }, onChange: {
            access.store(false, ordering: .releasing)
        }) else { return }
        // Блокировка до показа отменяет весь запрос, даже при быстрой разблокировке.
        // Старое уведомление не сбрасывает новую попытку с тем же URL.
        let revoked = Atomic(false)
        guard withObservationTracking({ canRead() }, onChange: { [weak self] in
            access.store(false, ordering: .releasing)
            revoked.store(true, ordering: .releasing)
            Task { @MainActor [weak self] in
                guard let self, self.fileRevoked else { return }
                self.reset(consuming: false)
            }
        }) else { return }
        reset()
        phase = .working
        fileName = url.lastPathComponent
        currentFile = (source, { revoked.load(ordering: .acquiring) }, {
            if source == .openIn { inbox.discardReservation(url) }
            onFinish()
        })
        do {
            let read = { @Sendable [fileName, importRepository, registry] in
                guard await canRead() else { throw CancellationError() }
                let data = try inbox.read(url, fromInbox: source == .openIn, access: access)
                let document = try Self.readDocument(data, fileName: fileName)
                try Task.checkCancellation()
                let hash = Self.fileHash(data)
                let history = try await importRepository.fileSnapshot(fileHash: hash)
                try Task.checkCancellation()
                return (document, history, registry.bestMatch(for: document))
            }
            guard let (document, history, parser) = try await perform(read) else { return }
            guard access.load(ordering: .acquiring) else { throw CancellationError() }
            self.document = document
            fileSnapshot = history
            if let parser {
                await parse(with: parser)
            } else {
                bankOptions = registry.parsers
                    .filter { $0.formats.contains(document.format) }
                    .map(BankOption.init)
                phase = bankOptions.isEmpty
                    ? .failed(String(localized: "Банк этой выписки пока не поддерживается."))
                    : .choosingBank
            }
        } catch where error is CancellationError || !access.load(ordering: .acquiring) {
            reset(consuming: false)
        } catch {
            // До закрытия ошибки ещё можно восстановить непрочитанную копию при перезапуске.
            phase = .failed(Self.message(for: error, during: .readFile))
        }
    }

    /// Повторное нажатие после закрытия выбора банка не запускает разбор заново.
    func choose(_ option: BankOption) async {
        guard phase == .choosingBank, !Task.isCancelled else { return }
        phase = .working
        await parse(with: option.parser)
    }

    /// Смена получателя отменяет сверку и оба согласия — на замену остатка и запоминание
    /// счёта. Быстрый возврат к прежнему счёту до конца расчёта не возвращает согласия.
    /// Ответы по переводам и категориям привязаны к счёту. При возврате сверяем
    /// историю и подбираем пары для полного состава строк без прежних отметок.
    func setTarget(_ target: Target) async {
        guard phase == .preview, !Task.isCancelled, target != .choose, target != self.target else { return }
        rememberAccount = false
        for id in holdDecisions.keys {
            categoryEdits[id] = nil
            transferSelection.forget(id)
        }
        holdDecisions.removeAll()
        plan?.useProposedOpeningBalance(false)
        postingResult = nil
        postingSelection = [:]
        acceptedOverlap = []
        self.target = target
        await replan()
    }

    /// Категорию могли скрыть или удалить на вкладке настроек, пока открыто превью.
    /// При изменении списка пересчитываем и подсказки правил, и ручные назначения.
    /// После ухода с вкладки продолжаем прерванное восстановление при первом событии,
    /// даже если справочник снова выглядит как до отката.
    /// Если расчёт начался со смены счёта или решения, прежний план уже неприменим.
    func observePreviewCategories() async {
        let batch = batchID
        do {
            for try await items in categoryRepository.observeCategories() {
                guard phase == .preview, batchID == batch, !Task.isCancelled else { return }
                if pendingReview != nil || items != categories.all {
                    await replan(keepPreviewOnCancel: work?.keepPreviewOnCancel ?? true)
                }
            }
        } catch {
            guard batchID == batch, !Task.isCancelled else { return }
            errorMessage = Self.message(for: error, during: .categories)
        }
    }

    /// Правка и зависимые от неё подсказки появляются в превью одновременно.
    /// Изменение подсказки само по себе не закрепляет категорию и не создаёт правило.
    /// Связь с парой определяем по сохранённому решению, включая скрытый
    /// переключатель. Ручная правка при пропуске одной стороны снимает пару
    /// до её явного возврата после отмены пропуска. Новое назначение на свободной
    /// строке заменяет отложенное и исключает её из следующего подбора.
    func setCategory(_ categoryID: FinanceCategory.ID?, for id: FinanceTransaction.ID) {
        guard phase == .preview, !isPlanning, var plan,
              let index = plan.newTransactions.firstIndex(where: { $0.id == id })
        else { return }
        let link = transferSelection.reserved.first {
            ($0.outgoing.id == id && $0.outgoing.importBatchID == batchID)
                || ($0.incoming.id == id && $0.incoming.importBatchID == batchID)
        }
        let edit = PreviewCategoryEdit(categoryID: categoryID, kind: plan.newTransactions[index].kind,
                                       originalHold: plan.replacedHoldByTransactionID[id], accountID: plan.account.id,
                                       isDeferred: link != nil)
        guard edit.apply(to: &plan, at: index, categories: categories) else { return }
        if let refresh = plan.snapshot.refreshCategories {
            do {
                plan.newTransactions = try refresh(plan.newTransactions)
            } catch is CancellationError {
                return
            } catch {
                invalidatePreview()
                return
            }
        }
        if var link {
            link.isExcluded = true
            transferSelection.choices[link.id] = link
        }
        categoryEdits[id] = edit
        self.plan = plan
    }

    /// Решение относится к обеим сторонам показанной пары. При повторном включении
    /// проверяем, что поиск подтвердил именно её, без замены встречной операции.
    /// При неоднозначности из-за правок в превью сохраняем отказ и остальные решения.
    /// Следующий переключатель отменяет пересчёт, сохраняя выбор остальных связей.
    /// Отложенная команда из закрытого превью не относится к новому файлу или счёту.
    func setIncluded(_ included: Bool, link: ImportLink) async {
        guard phase == .preview, !Task.isCancelled, let plan,
              target == (plan.isNewAccount ? .new : .existing(plan.account.id)),
              link.outgoing.importBatchID == batchID || link.incoming.importBatchID == batchID,
              var current = plan.links.first(where: { $0.id == link.id }) else { return }
        current.isExcluded = !included
        transferSelection.choices[current.id] = current
        await replan()
    }

    /// Общее условие для кнопки и записи. После ухода с вкладки расчёт может быть
    /// уже отменён, а отклонённый план ещё требует обновления.
    /// При восстановлении даже план нового счёта без пересечений недействителен.
    var canConfirm: Bool {
        session.canWrite && !fileRevoked && phase == .preview && !isPlanning && pendingReview == nil
            && plan?.hasChanges == true && !overlapBlocksImport && plan?.holdReview?.needsMoreChoices != true
            && (plan?.holdReview?.choices ?? [:]) == holdDecisions
    }

    /// Фиксируем именно показанные платежи до смены фазы и остановки наблюдения.
    /// Партия без новых строк может сохранять решения, снимать холды или отдельно
    /// исправлять начальный остаток по подтверждённому полному повтору.
    /// Ручной выбор и отдельное согласие запомнить счёт относятся к исходному снимку файла.
    /// Результат записи относится только к той партии, которую подтвердили.
    /// Если категорию удалили или ручная правка изменила подбор, сохраняем решения
    /// до обновления превью. Новые пары требуют повторного подтверждения.
    /// Повторно проверяем допуск после нажатия и удерживаем до публикации результата.
    func confirm() async {
        guard !Task.isCancelled, canConfirm, let plan, let fileSnapshot, session.beginWrite() else { return }
        defer { session.endWrite() }
        var snapshot = plan.snapshot
        snapshot.file = fileSnapshot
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
            fileHash: fileSnapshot.fileHash,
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
            guard session.canWrite, batchID == plan.batchID else { return }
            phase = .done(imported: plan.newTransactions.count)
        } catch where batchID != plan.batchID {
            return
        } catch ImportCommitError.stalePreview {
            invalidatePreview()
        } catch let reason as ImportCommitError where reason == .categoryDeleted
            || reason == .categoriesChanged || reason == .transferReviewRequired {
            // Для повторной сверки пар нужен тот же снимок, что и в исходном превью.
            phase = .preview
            acceptedOverlap = []
            pendingReview = reason
            await replan(keepPreviewOnCancel: true)
        } catch {
            phase = .failed(Self.message(for: error, during: .commit))
        }
    }

    /// Закрытие превью отменяет расчёт и сбрасывает несохранённое согласие, выбор и снимок файла.
    /// Удалённая отдельной командой подсказка не восстанавливается. При отзыве доступа
    /// оставляем запрос в очереди, чтобы повторное открытие началось без прежних решений.
    /// - Parameter consuming: при явной отмене завершаем запрос, при прерывании оставляем его в очереди.
    func reset(consuming: Bool = true) {
        cancelWork()
        if consuming { finishIncoming() } else { currentFile = nil }
        pendingReview = nil
        fileName = ""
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
        transferSelection = PreviewTransferSelection()
        holdDecisions = [:]
        categoryEdits = [:]
        target = .new
        accountSelection = nil
        rememberAccount = false
        fileSnapshot = nil
        batchID = UUID()
    }

    // MARK: - Внутреннее

    /// Забираем действие один раз. После начала восстановления старому экрану
    /// нельзя снимать запрос, который будет показан с восстановленными данными.
    private func finishIncoming() {
        let file = currentFile
        currentFile = nil
        guard let file, session.canWrite, !file.revoked() else { return }
        file.finish()
    }

    /// Остановка без ожидания: синхронный парсер ещё может заканчивать работу.
    /// Поздний результат проверки вкладки тоже отбрасываем. Саму задачу вкладки отменяет SwiftUI.
    private func cancelWork() {
        accountCheck = nil
        work?.cancel()
        work = nil
    }

    /// Ответ «Отдельная операция» добавляет строку для сравнения.
    /// Перестраиваем группы по уже показанной истории и проверяем,
    /// что каждая другая выбранная пара по-прежнему допустима.
    private nonisolated static func refreshPostings(
        before: ImportPlan, plan: ImportPlan, priorPostings: (query: PostingQuery, matches: PostingMatches),
        postingSelection: [FinanceTransaction.ID: FinanceTransaction.ID]
    ) throws -> PostingMatches {
        let old = before.postingCandidates.map(\.id)
        let current = plan.postingCandidates.map(\.id)
        let toggled = Set(before.holdReview?.rows.compactMap { row in
            (before.holdReview?.choices[row.id] == .separate) != (plan.holdReview?.choices[row.id] == .separate)
                ? row.id : nil
        } ?? [])
        guard !toggled.isEmpty,
              old.filter({ !toggled.contains($0) }) == current.filter({ !toggled.contains($0) }),
              priorPostings.query.incoming == old,
              priorPostings.query.usedPostingIDs == plan.snapshot.usedPostingIDs
        else { throw ImportCommitError.stalePreview }
        let refreshed = try PostingMatches(
            incoming: plan.postingCandidates, saved: Array(priorPostings.matches.reviewed),
            accounts: priorPostings.query.accounts, target: plan.account.id,
            statementFingerprints: plan.statementFingerprints,
            usedPostingIDs: plan.snapshot.usedPostingIDs, checkCancellation: Task.checkCancellation
        )
        var verified = 0
        for group in refreshed.groups {
            let saved = Set(group.saved.map(\.id))
            for incoming in group.incoming {
                if let id = postingSelection[incoming.id], saved.contains(id) { verified += 1 }
            }
        }
        guard verified == postingSelection.count else { throw ImportCommitError.stalePreview }
        return refreshed
    }

    /// Выполняет один этап вне главного актора. Отмена вызывающей задачи прерывает
    /// и фоновую работу. Поздний результат или ошибка не затрагивают следующий этап.
    /// - Parameter keepPreviewOnCancel: можно ли вернуть управление с прежним планом при отмене.
    /// - Returns: результат текущего этапа или nil, если его отменили или заменили.
    private func perform<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value, keepPreviewOnCancel: Bool = false
    ) async throws -> Value? {
        work?.cancel()
        let id = UUID()
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try await operation()
        }
        work = (id, keepPreviewOnCancel, { task.cancel() })
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        guard work?.id == id else { return nil }
        work = nil
        guard !Task.isCancelled, !fileRevoked else {
            if fileRevoked || !keepPreviewOnCancel { reset(consuming: false) }
            return nil
        }
        return try result.get()
    }

    /// При точном повторе файла приоритет у прошлого выбора пользователя.
    /// Счета читаем и при открытии извне до первой подписки, и после её остановки.
    /// Для форматов с разными масками в том же отменяемом этапе читаем подсказку.
    private func parse(with parser: any StatementParser) async {
        guard let document else { return }
        var action = Action.parse
        do {
            let parse = { @Sendable in
                var statement = try parser.parse(document)
                try Task.checkCancellation()
                let key = statement.accountKey(for: parser.bank)
                // Временное предложение нового счёта тоже не должно унаследовать ложную маску.
                if statement.accountHint.source != nil && key == nil { statement.accountHint.maskedNumber = nil }
                try Task.checkCancellation()
                return (statement, ImportPlanner.proposedAccount(for: statement, bank: parser.bank), key)
            }
            guard let (statement, proposed, key) = try await perform(parse) else { return }
            guard !statement.rows.isEmpty else {
                let message = statement.warnings.isEmpty
                    ? String(localized: "В выписке нет операций.")
                    : String(localized: "Нет операций для импорта.")
                phase = .failed(message, warnings: statement.warnings)
                return
            }
            action = .preview
            let before = accounts
            let load = { @Sendable [accountRepository, importRepository] in
                var stream = accountRepository.observeAccounts().makeAsyncIterator()
                guard let live = try await stream.next() else { throw ImportCommitError.stalePreview }
                try Task.checkCancellation()
                var selection: ImportAccountSelection?
                if let key { selection = try await importRepository.accountSelection(for: key) }
                try Task.checkCancellation()
                return (live, selection)
            }
            guard let (live, selection) = try await perform(load) else { return }
            // Не затираем более свежее событие постоянной подписки.
            if accounts == before { accounts = live }
            accountSelection = selection
            self.statement = statement
            bank = parser.bank
            proposedAccount = proposed
            initialAccountIDs = matchingAccountIDs
            target = initialTarget(for: statement, bank: parser.bank)
            await replan()
        } catch {
            phase = .failed(Self.message(for: error, during: action))
        }
    }

    /// Останавливаем пересчёт и отзываем согласие, данное для устаревшего превью.
    private func invalidatePreview() {
        cancelWork()
        fileSnapshot = nil
        accountSelection = nil
        rememberAccount = false
        holdDecisions.removeAll()
        acceptedOverlap = []
        plan = nil
        phase = .failed(Self.message(for: ImportCommitError.stalePreview))
    }

    /// Фиксируем счёт, выписку и решения до первого ожидания. Расчёт читает только
    /// этот снимок и репозитории. Новая команда прерывает предыдущий поиск пар.
    /// Для проверки полного повтора берём все действующие партии из исходного снимка файла.
    /// Для выписок по дате проведения читаем начало всей истории отдельно от окна
    /// покупок. Состав периода нужен только при возможном повторе того же файла.
    /// Снятые холды нужны только для сверки стыков страниц по счёту выписки.
    /// Ручной выбор, включая «Без категории», исключает строку из автоматического
    /// поиска до распределения пар. Скрытие категории отменяет только назначение.
    /// Обе стороны снятых связей остаются занятыми до явного возврата той же пары.
    /// На фоновой задаче сверяем историю уже показанных пар. Результат нового
    /// подбора и относящиеся к нему решения публикуем вместе после всех проверок.
    /// Поиск переводов видит обычную историю. В снимок для записи входят только
    /// те холды, которые этот план заменяет или отменяет.
    /// Только опубликованный план получает предупреждение об откате, даже при смене наблюдателя.
    /// - Parameter keepPreviewOnCancel: сохранить правки при отмене обновления категорий,
    ///   в том числе после отката. Возможность записи отдельно проверяет `canConfirm`.
    private func replan(keepPreviewOnCancel: Bool = false) async {
        guard let statement, let bank, let proposedAccount, let fileSnapshot else { return }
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
        let build = { @Sendable [
            transactionRepository, accountRepository, categorizer, categoryRepository,
            transferSelection, postingSelection, holdDecisions, acceptedOverlap, batchID, categoryEdits, previous = plan,
            priorPostings = postingResult, previousFileBatches = fileSnapshot.activeBatches
        ] in
            let fingerprints = isNew ? ImportFingerprints()
                : try await transactionRepository.importFingerprints(accountID: account.id)
            try Task.checkCancellation()
            var earliest: Date?
            var postingPeriodRows: [FinanceTransaction] = []
            if !isNew, bank.usesPostingDatesForBalance {
                let sameFile = previousFileBatches.first?.accountID == account.id
                let repeatPeriod = sameFile && statement.openingBalance != account.openingBalance ? statement.period : nil
                (earliest, postingPeriodRows) = try await transactionRepository.postingHistory(
                    accountID: account.id, bankName: bank.name, period: repeatPeriod
                )
            } else if !isNew {
                earliest = try await transactionRepository.earliestBookedAt(accountID: account.id)
            }
            try Task.checkCancellation()
            let dates = statement.rows.map(\.bookedAt)
            let deletedAccounts = try await accountRepository.deletedAccountIDs()
            try Task.checkCancellation()
            var recent: [FinanceTransaction] = []
            var accountTransactions: [FinanceTransaction] = []
            if let first = dates.min(), let last = dates.max() {
                let interval = TransferMatcher.searchInterval(first: first, last: last)
                recent = try await transactionRepository.transactions(TransactionQuery(interval: interval))
                try Task.checkCancellation()
                if !isNew {
                    // Холды счёта, которые выписка может провести или отменить, и уже проведённые операции.
                    let start = min(first, statement.period?.start ?? first).addingTimeInterval(-HoldMatcher.window)
                    let end = max(last, statement.period?.end ?? last).addingTimeInterval(HoldMatcher.window + 1)
                    var query = TransactionQuery(interval: DateInterval(start: start, end: end), accountID: account.id)
                    query.includeSupersededHolds = statement.rows.contains { $0.previousPageDescription != nil }
                    accountTransactions = try await transactionRepository.transactions(query)
                    let missing = try ImportDeduplicator.missingRepeatKeys(
                        for: statement.rows, accountID: account.id, existing: fingerprints.exact,
                        history: accountTransactions, checkCancellation: Task.checkCancellation
                    )
                    // Короткие запросы не зависят от лимита параметров SQLite.
                    let keys = Array(missing)
                    for start in stride(from: 0, to: keys.count, by: 400) {
                        try Task.checkCancellation()
                        var lookup = TransactionQuery(accountID: account.id)
                        lookup.repeatedPostings = Set(keys[start...].prefix(400))
                        accountTransactions += try await transactionRepository.transactions(lookup)
                    }
                }
            }
            let categories = PreviewCategories(try await categoryRepository.categories())
            try Task.checkCancellation()
            let skipped = Set(postingSelection.keys)
            let decisions = try PreviewTransferDecisions(
                accountID: account.id, batchID: batchID, previous: previous, recent: recent,
                selection: transferSelection, categoryEdits: categoryEdits, categories: categories, skipped: skipped
            )
            var plan = try ImportPlanner.plan(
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
                postingPeriodRows: postingPeriodRows,
                previousFileBatches: previousFileBatches,
                walletName: String(localized: "Наличные"),
                manualCategories: decisions.manualCategories,
                unavailableCategories: decisions.unavailableCategories,
                deferredCategoryIDs: decisions.deferredCategoryIDs,
                excludedLinks: decisions.excludedLinks,
                fingerprintBatches: fingerprints.batches,
                holdDecisions: holdDecisions,
                excludedPostingIDs: skipped,
                batchID: batchID,
                checkCancellation: Task.checkCancellation
            )
            try Task.checkCancellation()
            let updatedSelection = try decisions.validatedSelection(for: plan)
            try Task.checkCancellation()
            // Пересчёт из-за изменения справочника не должен незаметно
            // заменить снимок проверенных операций или отменяемых и проводимых холдов.
            guard (plan.holdReview?.choices ?? [:]) == holdDecisions else {
                throw ImportCommitError.stalePreview
            }
            if let previous, previous.batchID == plan.batchID, previous.account.id == plan.account.id,
               previous.snapshot.openingBalanceRows != plan.snapshot.openingBalanceRows
                   || Set(previous.cancelledHolds) != Set(plan.cancelledHolds)
                   || previous.automaticReplacements != plan.automaticReplacements
                   || previous.holdReview?.candidates != plan.holdReview?.candidates
                   || previous.holdReview?.positions != plan.holdReview?.positions
                   || previous.snapshot.holdWindow?.pending != plan.snapshot.holdWindow?.pending
                   || previous.snapshot.holdBatches != plan.snapshot.holdBatches {
                throw ImportCommitError.stalePreview
            }
            try decisions.applyEdits(to: &plan, categories: categories)
            // Учитываем правки до подбора правил, в том числе при повторном
            // расчёте после смены связи перевода или обновления справочника.
            plan.newTransactions = try await categorizer.categorizeForImport(
                plan.newTransactions, snapshot: &plan.snapshot
            )
            try Task.checkCancellation()
            plan.walletTransactions = try await categorizer.categorize(plan.walletTransactions)
            try Task.checkCancellation()
            // У ручной операции нет отпечатка. Если она сдвинула начало истории,
            // прежнее согласие на замену остатка или на пересечение больше не действует.
            if let before = previous, before.account.id == plan.account.id,
               before.snapshot.earliest != plan.snapshot.earliest,
               !postingSelection.isEmpty || !acceptedOverlap.isEmpty || before.updatesOpeningBalance {
                throw ImportCommitError.stalePreview
            }
            // Не подменяем снимок истории при смене связи или обновлении справочника.
            var updatedMatches: PostingMatches?
            if !postingSelection.isEmpty {
                guard let before = previous,
                      before.snapshot.fingerprints == plan.snapshot.fingerprints,
                      before.snapshot.confirmedPostings == plan.snapshot.confirmedPostings,
                      Set(plan.excludedPostings.map(\.id)) == Set(postingSelection.keys)
                else { throw ImportCommitError.stalePreview }
                let old = before.postingCandidates.map(\.id)
                let current = plan.postingCandidates.map(\.id)
                if old != current {
                    guard let priorPostings else { throw ImportCommitError.stalePreview }
                    updatedMatches = try Self.refreshPostings(
                        before: before, plan: plan, priorPostings: priorPostings, postingSelection: postingSelection
                    )
                }
            }
            return (plan, categories, updatedSelection, updatedMatches)
        }
        do {
            guard let (plan, categories, updatedSelection, updated) = try await perform(build, keepPreviewOnCancel: keepPreviewOnCancel)
            else { return }
            // За время расчёта могли измениться сам счёт и состав пересекающихся партий.
            guard isNew ? matchingAccountIDs == initialAccountIDs : accounts.contains(account),
                  postingSelection.isEmpty || postingMatches != nil else { throw ImportCommitError.stalePreview }
            let before = self.plan
            transferSelection = updatedSelection
            self.categories = categories
            self.plan = plan
            if let updated {
                guard let query = postingQuery, updated.reviewed == postingResult?.matches.reviewed,
                      query.accounts == postingResult?.query.accounts else { throw ImportCommitError.stalePreview }
                postingResult = (query, updated)
            }
            checkOpeningBalanceOverlap()
            // Сначала учитываем актуальные периоды. При неизменных получателе, сумме
            // и выборе пар пересчёт категорий и переводов не отменяет отдельное согласие.
            if let before, before.account.id == plan.account.id, before.updatesOpeningBalance,
               let proposed = before.proposedOpeningBalance, self.plan?.proposedOpeningBalance == proposed,
               before.excludedPostings.map(\.id) == plan.excludedPostings.map(\.id) {
                self.plan?.useProposedOpeningBalance(true)
            }
            phase = .preview
            if let reason = pendingReview {
                pendingReview = nil
                errorMessage = Self.message(for: reason, during: .commit)
            }
        } catch let unavailable as PreviewTransferDecisions.UnavailableLink {
            // Отменяем только запрос на возврат этой пары. За время расчёта
            // пользователь мог переключить и другие связи, их тоже учитываем.
            transferSelection.choices[unavailable.id]?.isExcluded = true
            let batch = batchID
            await replan(keepPreviewOnCancel: keepPreviewOnCancel)
            if batchID == batch, phase == .preview, plan?.links.contains(where: {
                $0.id == unavailable.id && $0.isExcluded
            }) == true {
                errorMessage = Self.message(for: unavailable, during: .preview)
            }
        } catch ImportCommitError.stalePreview {
            invalidatePreview()
        } catch {
            // perform проверяет идентификатор задачи до извлечения
            // результата. Ошибка отменённой задачи сюда не попадёт.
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

    /// Диалог может вернуть выбор, когда уже начат другой запрос. В этом случае
    /// выбранный файл дождётся освобождения экрана без отмены текущего импорта.
    func filePickerSucceeded() {
        guard !hasIncomingRequest else { return }
        switch phase {
        case .failed, .done: reset()
        case .idle, .working, .choosingBank, .preview: break
        }
    }

    /// Отмена системного диалога не является ошибкой и не сбрасывает предыдущий результат.
    func filePickerFailed(_ error: any Error) {
        guard !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled,
              (error as? URLError)?.code != .cancelled else { return }
        errorMessage = Self.message(for: error, during: .pickFile)
    }

    /// Отдельно переводим служебные причины и оставляем заголовки и значения банка дословными.
    /// При сохранении одинаково сообщаем о нехватке места в хранилище и файловой системе.
    /// Если сумма или остаток вне диапазона, явно сообщаем об отказе в сохранении.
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
            case .amountOutOfRange:
                String(localized: "Сумма в выписке слишком велика или содержит лишние знаки после запятой. Проверьте файл.", bundle: bundle)
            case let .missingColumn(name):
                String(localized: "Не удалось разобрать выписку: не найдено «\(name)».", bundle: bundle)
            case let .invalidValue(line, field, value):
                String(localized: "Не удалось разобрать выписку: строка \(line), \(field) «\(value)».", bundle: bundle)
            }
        case ImportFileError.unsupported:
            return String(localized: "Формат файла не поддерживается.", bundle: bundle)
        case ImportFileError.unreadable:
            return String(localized: "Не удалось прочитать файл. Сохраните CSV в кодировке UTF-8 или Windows-1251.", bundle: bundle)
        case MoneyError.outOfRange:
            return String(localized: "Сумма или остаток по счёту выходит за допустимые пределы. Изменения не сохранены.", bundle: bundle)
        case ImportCommitError.transactionChanged, ImportCommitError.stalePreview:
            return String(localized: "Операции изменились, пока шёл импорт. Выберите файл ещё раз.", bundle: bundle)
        case ImportCommitError.categoriesChanged:
            return String(localized: "Категории в превью изменились. Проверьте операции и подтвердите импорт ещё раз.", bundle: bundle)
        case is PreviewTransferDecisions.UnavailableLink:
            return String(localized: "Эту пару нельзя восстановить. Проверьте отметки повторов и категории.", bundle: bundle)
        case ImportCommitError.transferReviewRequired:
            return String(localized: "Выбор категории изменил пары переводов. Проверьте их и повторите импорт.", bundle: bundle)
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
