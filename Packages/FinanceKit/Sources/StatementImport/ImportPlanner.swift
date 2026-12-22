import Domain
import Foundation

/// Связь, найденная при импорте: перевод между своими счетами или снятие наличных.
/// В превью её можно снять, тогда обе операции останутся доходом и расходом.
public struct ImportLink: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case transfer, cash }

    /// Идентификатор пары (`transferPairID`): одинаковый при повторном планировании.
    public var id: UUID
    public var kind: Kind
    public var outgoing: FinanceTransaction
    public var incoming: FinanceTransaction
    public var isExcluded: Bool
}

/// Что будет записано в базу после подтверждения импорта.
public struct ImportPlan: Sendable {
    public var statement: ParsedStatement
    public var bank: BankInfo
    public var account: Account
    public package(set) var snapshot: ImportSnapshot
    public var isNewAccount: Bool
    public var batchID: UUID
    /// Новые операции выписки (уже с отметками переводов).
    public var newTransactions: [FinanceTransaction]
    /// Вторые стороны снятия наличных в кошельках.
    public var walletTransactions: [FinanceTransaction]
    /// Кошельки «Наличные», которых ещё нет в приложении.
    public var newWallets: [Account]
    /// Уже сохранённые операции других выписок, ставшие стороной перевода (уже с отметкой).
    public var updatedTransactions: [FinanceTransaction]
    /// Точечные обновления для базы. При записи их состав сверяется со снимком превью.
    public var transferLinks: [TransferLink] {
        updatedTransactions.compactMap(TransferLink.init)
    }
    /// Строки, которые уже импортированы раньше (и холды, уже сохранённые проведёнными).
    public var duplicates: Int
    /// Строки для сверки до применения решений и поиска переводов.
    package let postingCandidates: [FinanceTransaction]
    /// Исходные отпечатки всех строк документа с учётом номера повтора для любого банка.
    /// При сверке с прежней разметкой страниц их не заменяем восстановленными ключами.
    package let statementFingerprints: Set<String>
    /// Явно исключённые строки. Их отпечатки сохраняются отдельно от платежей.
    package let excludedPostings: [FinanceTransaction]
    /// Предложение при проверенном полном повторе или частичном пересечении выписок.
    /// В запись попадает только с отдельного согласия на замену начального остатка.
    package private(set) var proposedOpeningBalance: Money?

    /// Периоды могут пересекаться и до первого проведения. Когда история партий
    /// подтвердила пересечение, автоматическая замена становится отдельным выбором.
    package mutating func requireOpeningBalanceConsent() {
        guard updatesOpeningBalance, proposedOpeningBalance == nil else { return }
        proposedOpeningBalance = account.openingBalance
        useProposedOpeningBalance(false)
    }

    /// Начальный остаток и данные для отката меняются вместе, иначе отмена
    /// партии могла бы вернуть сумму, которой на счёте до импорта не было.
    package mutating func useProposedOpeningBalance(_ enabled: Bool) {
        guard let original = snapshot.account, let proposedOpeningBalance else { return }
        account.openingBalance = enabled ? proposedOpeningBalance : original.openingBalance
        updatesOpeningBalance = enabled
        previousOpeningBalance = enabled ? original.openingBalance : nil
    }

    public var links: [ImportLink]
    /// Начальный остаток меняется только для выписки, начинающейся не позже
    /// начала учтённой истории. При полном повторе и частичном пересечении
    /// по дате проведения нужно отдельное согласие.
    public var updatesOpeningBalance = false
    /// Начальный остаток счёта до замены: партия хранит его, чтобы откат импорта вернул прежний.
    public var previousOpeningBalance: Money?
    /// Между концом выписки и первой операцией счёта больше `ImportPlanner.historyGap`:
    /// возможно, пропущен период, и остаток сойдётся только после его импорта.
    public var mayMissPeriod = false
    /// Сохранённые холды, которые эта выписка принесла проведёнными: они удаляются.
    public var replacedHolds: [FinanceTransaction] = []
    /// Исходный холд по ID проведённой строки, для проверки ручных правок при пересчёте.
    package let replacedHoldByTransactionID: [FinanceTransaction.ID: FinanceTransaction]
    /// Сохранённые холды, отменённые банком (см. `HoldMatcher.expiry`): они удаляются.
    public var cancelledHolds: [FinanceTransaction] = []
    /// Холды новых строк выписки.
    public var newHoldCount: Int { newTransactions.filter(\.isPending).count }
    /// Спорные проведения полной выписки. Выбор хранится только до закрытия превью.
    package var holdReview: HoldReview?

    /// Ручной выбор может менять только выбранное проведение. При пересчёте
    /// автоматические замены должны по-прежнему опираться на тот же снимок.
    package var automaticReplacements: [FinanceTransaction.ID: FinanceTransaction] {
        guard let holdReview else { return replacedHoldByTransactionID }
        return replacedHoldByTransactionID.filter { holdReview.choices[$0.key] == nil }
    }

    /// Холды, которые удаляет импорт: откат партии их вернёт.
    public var supersededHolds: [FinanceTransaction.ID] { (replacedHolds + cancelledHolds).map(\.id) }

    /// Все строки уже на счёте. Единственный доступный выбор — исправить начальный остаток.
    package var onlyOpeningBalance: Bool { snapshot.openingBalanceRows != nil }

    /// Показ предложения без согласия не создаёт партию. Снятие холда и выбор
    /// повторов по-прежнему можно сохранить отдельно от новых операций.
    public var hasChanges: Bool {
        !newTransactions.isEmpty || !cancelledHolds.isEmpty || !excludedPostings.isEmpty
            || (onlyOpeningBalance && updatesOpeningBalance)
    }

    /// История запомнит пары даже при полном пересечении. Денежных изменений нет.
    package var onlyPostingDecisions: Bool {
        !excludedPostings.isEmpty && newTransactions.isEmpty && cancelledHolds.isEmpty
    }

    public var accountsToSave: [Account] { (isNewAccount || updatesOpeningBalance ? [account] : []) + newWallets }
    /// Новые операции; уже сохранённые обновляются точечно через `transferLinks`.
    public var transactionsToSave: [FinanceTransaction] { newTransactions + walletTransactions }
}

/// Готовит импорт выписки: счёт, дубли, переводы и снятие наличных. Ничего не пишет в базу.
public enum ImportPlanner {
    static let namespace = UUID(uuidString: "3F8B1D2C-7A64-4E59-B0C1-9D2E6F7A8B31")!

    /// Счёт приложения для выписки: тот же банк, валюта и последние цифры карты или счёта.
    /// При совпадающих масках порядок счетов не разрешает неоднозначность. Для двух форматов
    /// нужна отдельная проверка происхождения маски и сохранённой подсказки в превью.
    public static func matchAccount(for hint: AccountHint, bank: BankInfo, among accounts: [Account]) -> Account? {
        let matches = matchingAccounts(for: hint, bank: bank, among: accounts)
        return matches.count == 1 ? matches[0] : nil
    }

    /// Превью различает отсутствие подходящего счёта и несколько совпадений.
    /// У форматов без номера (например, «Оплати») сравниваем банк и валюту.
    package static func matchingAccounts(for hint: AccountHint, bank: BankInfo, among accounts: [Account]) -> [Account] {
        guard hint.source == nil else { return [] }
        let candidates = accounts.filter { account in
            account.deletedAt == nil && account.kind != .cash
                && account.bankID == bank.id
                && (hint.currency == nil || account.currency == hint.currency)
        }
        if let digits = hint.maskedNumber.map(lastDigits), !digits.isEmpty {
            return candidates.filter { $0.maskedNumber.map(lastDigits) == digits }
        }
        return candidates
    }

    /// Новый счёт по выписке: «Приорбанк •• 4321».
    /// Начальный остаток берётся из выписки, чтобы после импорта остаток счёта совпал с банком.
    public static func proposedAccount(for statement: ParsedStatement, bank: BankInfo, now: Date = .now) -> Account {
        let digits = statement.accountHint.maskedNumber.map(lastDigits).flatMap { $0.isEmpty ? nil : $0 }
        let currency = statement.accountHint.currency ?? statement.rows.first?.amount.currency ?? .byn
        return Account(
            name: digits.map { "\(bank.displayName) •• \($0)" } ?? "\(bank.displayName) \(currency.code)",
            kind: digits == nil ? .current : .card,
            currency: currency,
            bankID: bank.id,
            maskedNumber: digits.map { "•• \($0)" },
            openingBalance: openingBalance(of: statement, currency: currency),
            createdAt: now,
            updatedAt: now
        )
    }

    /// Остаток на начало периода выписки в валюте счёта. Если банк дал только конечный остаток,
    /// начальный восстанавливается вычитанием операций в Int128, без переполнения оборота.
    /// При отсутствии остатков или результате вне диапазона хранения возвращает `nil`.
    static func openingBalance(of statement: ParsedStatement, currency: Currency) -> Money? {
        if let opening = statement.openingBalance, opening.currency == currency {
            return Money.canStore(opening.minorUnits) ? opening : nil
        }
        guard let closing = statement.closingBalance, closing.currency == currency,
              Money.canStore(closing.minorUnits) else { return nil }
        let turnover = statement.rows
            .filter { $0.amount.currency == currency }
            .reduce(Int128(0)) { $0 + Int128($1.amount.minorUnits) }
        guard let result = Int64(exactly: Int128(closing.minorUnits) - turnover),
              Money.canStore(result) else { return nil }
        return Money(minorUnits: result, currency: currency)
    }

    /// Строит превью и снимок, по которому хранилище проверит актуальность плана.
    ///
    /// Отпечаток определяет идентичность строки при повторном импорте. Ключ продавца
    /// для этого не подходит — за один день возможны несколько одинаковых покупок.
    /// При пересчёте превью передайте тот же `batchID` и исходные снятые связи.
    /// Обе стороны снятого перевода заняты до явного возврата этой пары. В превью
    /// связь остаётся доступна для переключения, в запись её стороны не передаются как перевод.
    ///
    /// - Parameters:
    ///   - existingFingerprints: все собственные отпечатки счёта, включая удалённые пользователем строки.
    ///     Ограничение периодом выписки нарушит проверку снимка при сохранении.
    ///   - confirmedPostings: ранее подтверждённые описания тех же платежей из других выписок.
    ///   - existingAccounts: все счета приложения (для кошельков наличных).
    ///   - earliestTransactionDate: начало всей действующей истории счёта или `nil`, если он пуст.
    ///     Для банка с `usesPostingDatesForBalance` передайте минимум из `postingHistory`,
    ///     для остальных банков используйте `earliestBookedAt`. Окно поиска пар его не ограничивает.
    ///   - deletedAccountIDs: удалённые счета: их идентификаторы новым кошелькам не достаются.
    ///   - recentTransactions: сохранённые операции всех счетов за период выписки с запасом
    ///     в два окна поиска переводов с каждой стороны. Первое охватывает встречные
    ///     операции, второе — их конкурентов. Снимок сохраняет кандидатов до разметки.
    ///   - accountTransactions: действующие операции счёта за период с запасом `HoldMatcher.window`.
    ///     Для сверки переноса между страницами выборка может также содержать снятые импортом
    ///     холды. При полном повторе состав выписки подтверждают только действующие операции.
    ///     На совпавшее проведение до поиска пар переносятся заметка, закреплённая
    ///     категория и явное решение пользователя о переводе с исходного холда.
    ///   - postingPeriodRows: для полного повтора по проведению передайте строки
    ///     из того же снимка `postingHistory`. Покупки могли быть раньше начала выписки.
    ///   - previousFileBatches: действующие партии по хешу этого файла, новые сверху.
    ///     Для счёта без банка и для пересекающихся форматов все операции должны
    ///     принадлежать одной исходной партии этого банка. Подсказка этого не доказывает.
    ///   - walletName: имя для нового кошелька наличных (локализованное).
    ///   - manualCategories: проверенные ручные решения по ID новых строк до подбора пар.
    ///     Отсутствие ключа разрешает автоматику, значение `nil` закрепляет «Без категории».
    ///   - unavailableCategories: строки, чьи ручные категории стали недоступны.
    ///     Правила могут подсказать новую категорию, но перевод автоматически не назначаем.
    ///   - deferredCategoryIDs: строки с отложенным ручным выбором. Разрешаем подбор
    ///     пары. Строки, оставшиеся без пары, получают категорию и выбывают
    ///     из подбора до фиксации остальных связей и их снимка для записи.
    ///   - excludedLinks: снятые связи текущего счёта с обеими исходными операциями.
    ///     Даже когда одну из строк временно зачли как повтор, вторая сторона
    ///     остаётся исключённой. При возврате строки восстанавливаем переключатель.
    ///   - fingerprintBatches: исходные партии отпечатков, включая удалённые
    ///     и перемещённые за пределы периода покупки. Сверяем при записи вместе с ключами.
    ///   - holdDecisions: решения для спорных проведений этого счёта. Возможные пары
    ///     строятся заново. При расхождении нужно отклонить устаревшие решения.
    ///   - excludedPostingIDs: только подтверждённые повторы на существующем счёте.
    ///     Снимок пар проверяется отдельно при записи. Холды и их проведения недоступны для выбора.
    ///   - checkCancellation: проверка отмены для фонового превью. При ошибке план не выдаётся.
    public static func plan(
        statement: ParsedStatement,
        bank: BankInfo,
        account: Account,
        isNewAccount: Bool,
        existingFingerprints: Set<String>,
        confirmedPostings: [String: ImportFingerprints.Confirmation] = [:],
        existingAccounts: [Account],
        earliestTransactionDate: Date?,
        deletedAccountIDs: Set<Account.ID> = [],
        recentTransactions: [FinanceTransaction],
        accountTransactions: [FinanceTransaction] = [],
        postingPeriodRows: [FinanceTransaction] = [],
        previousFileBatches: [ImportBatch] = [],
        walletName: String,
        manualCategories: [FinanceTransaction.ID: FinanceCategory.ID?] = [:],
        unavailableCategories: Set<FinanceTransaction.ID> = [],
        deferredCategoryIDs: Set<FinanceTransaction.ID> = [],
        excludedLinks: [ImportLink] = [],
        fingerprintBatches: [String: UUID]? = nil,
        holdDecisions: [FinanceTransaction.ID: HoldDecision] = [:],
        excludedPostingIDs: Set<FinanceTransaction.ID> = [],
        batchID: UUID = UUID(),
        now: Date = .now,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> ImportPlan {
        try checkCancellation?()
        let existingAccount = isNewAccount ? nil : account
        var account = account
        let originalOpeningBalance = account.openingBalance
        var updatesOpeningBalance = false
        if !isNewAccount {
            updatesOpeningBalance = updateOpeningBalance(
                of: &account, from: statement, bank: bank, earliestTransactionDate: earliestTransactionDate
            )
        }
        // Исходные ключи нужны каждому банку для проверки точных повторов.
        // Передаём тот же массив в сверку, не вычисляя хеши повторно.
        let ordered = try ImportDeduplicator.fingerprints(
            for: statement.rows, accountID: account.id, checkCancellation: checkCancellation
        )
        let statementFingerprints = Set(ordered)
        // Сначала учитываем прямое совпадение, даже если исходная строка в конце файла.
        // Из разных подтверждённых описаний одного платежа зачесть можно только одно.
        var existing = existingFingerprints
        var usedPostingIDs = Set<FinanceTransaction.ID>()
        if !bank.hasOverlappingFormats {
            existing.formUnion(confirmedPostings.keys)
        } else if !confirmedPostings.isEmpty {
            for fingerprint in ordered {
                try checkCancellation?()
                guard let prior = confirmedPostings[fingerprint], !existing.contains(fingerprint),
                      prior.originalFingerprint.map(statementFingerprints.contains) != true,
                      usedPostingIDs.insert(prior.transactionID).inserted else { continue }
                existing.insert(fingerprint)
            }
        }
        let incomplete = statement.warnings.contains { !$0.isInformational }
        let accountHistory = accountTransactions.filter { $0.accountID == account.id }
        let formerBatches = Set(previousFileBatches.compactMap { batch -> UUID? in
            guard batch.accountID == account.id, batch.rolledBackAt == nil, batch.bankName == bank.name,
                  batch.fileHash?.isEmpty == false else { return nil }
            return batch.id
        })
        let split = try ImportDeduplicator.resolve(
            statement.rows, accountID: account.id, existing: existing,
            formerBatches: formerBatches, fingerprintBatches: fingerprintBatches,
            incomplete: incomplete, accountHistory: accountHistory, initial: ordered, checkCancellation: checkCancellation
        )
        var imported = try split.new.map { row, fingerprint in
            try checkCancellation?()
            return FinanceTransaction(
                // Постоянный идентификатор: превью можно пересчитать, а снятые связи останутся теми же.
                id: FinanceTransaction.ID(UUID(v5: "\(account.id.rawValue.uuidString)|\(fingerprint)", namespace: namespace)),
                accountID: account.id,
                bookedAt: row.bookedAt,
                postedAt: row.postedAt,
                amount: row.amount,
                originalAmount: row.originalAmount,
                merchantRaw: row.description,
                mcc: row.mcc,
                source: .imported,
                importBatchID: batchID,
                fingerprint: fingerprint,
                isPending: row.isPending,
                createdAt: now,
                updatedAt: now
            )
        }

        // Холды: проведённые строки заменяют сохранённые холды, а холды старой выписки,
        // уже сохранённые проведёнными, не импортируются.
        let exactOnly: Set<FinanceTransaction.ID> = split.previousStatus.isEmpty ? [] : Set(imported.compactMap { item in
            guard let key = item.fingerprint, split.previousStatus[key]?.exactOnly == true else { return nil }
            return item.id
        })
        // Если строка могла пропасть, соседняя покупка на ту же сумму не доказывает
        // проведение холда. Не снимаем его ни по совпадению, ни по давности.
        var evidence = split.evidence
        if !evidence.repeated.isEmpty, accountHistory.contains(where: { $0.isPending && $0.deletedAt == nil }) {
            evidence.batches = fingerprintBatches
        }
        var holds = try HoldMatcher.resolve(
            new: split.previousStatus.isEmpty ? imported : imported.map(split.forHoldMatching),
            existing: accountHistory,
            statementFingerprints: split.fingerprints,
            period: statement.period,
            incomplete: incomplete, hasDeferredRows: split.deferredCount > 0,
            exactOnly: exactOnly, evidence: evidence, checkCancellation: checkCancellation
        )
        try checkCancellation?()
        let review = try HoldReview(
            imported: imported, positions: split.newPositions, choices: holdDecisions,
            resolution: &holds, checkCancellation: checkCancellation
        )
        imported.removeAll { holds.alreadyPosted.contains($0.id) }
        var statement = statement
        let deferredCount = holds.deferred.count + split.deferredCount
        if deferredCount > 0 {
            // До сверки не списываем сумму второй раз. Отложенные строки
            // не получают отпечатка, категории, пары перевода или кошелька.
            imported.removeAll { holds.deferred.contains($0.id) }
            let reason: ParseWarning.Reason
            if split.deferredCount > 0 || !split.evidence.disputed.isEmpty {
                reason = .deferredTransactions(count: deferredCount)
            } else if incomplete {
                reason = .deferredHolds(count: deferredCount)
            } else {
                reason = .ambiguousHolds(count: deferredCount)
            }
            statement.warnings.append(ParseWarning(reason: reason))
            account.openingBalance = originalOpeningBalance
            updatesOpeningBalance = false
        }
        for index in imported.indices {
            holds.applyDecisions(to: &imported[index])
        }

        // Нумерацию одинаковых строк и решения по холдам уже получили по полной
        // выписке. Снятия, переводы и категории строим только для оставшихся строк.
        let candidates = bank.hasOverlappingFormats ? imported.filter {
            $0.postedAt != nil && !$0.isPending && !$0.amount.isZero
                && $0.amount.currency == account.currency && holds.replaced[$0.id] == nil
                // Второе описание уже занятого платежа остаётся отдельной строкой.
                // Его прежнюю связь нельзя переназначить другому платежу молча.
                && $0.fingerprint.flatMap { confirmedPostings[$0] } == nil
        } : []
        let skipped = isNewAccount ? [] : candidates.filter { excludedPostingIDs.contains($0.id) }
        if !skipped.isEmpty {
            let ids = Set(skipped.map(\.id))
            imported.removeAll { ids.contains($0.id) }
        }

        // Даже до выбора пары пересечение по проведению требует согласия на замену.
        // У удалённой строки отпечаток остаётся, хотя минимум её уже не учитывает.
        let firstInPeriod = earliestTransactionDate.flatMap { statement.period?.contains($0) } ?? false
        let overlapsHistory = bank.usesPostingDatesForBalance && (firstInPeriod || !split.duplicates.isEmpty)
        var proposedOpeningBalance: Money?
        var openingBalanceRows: Set<FinanceTransaction>?
        if updatesOpeningBalance, imported.isEmpty {
            // Без новых строк нельзя менять остаток заодно с отменой холда или выбором повторов.
            account.openingBalance = originalOpeningBalance
            updatesOpeningBalance = false
            if split.new.isEmpty, holds.cancelled.isEmpty, earliestTransactionDate != nil,
               previousFileBatches.isEmpty || previousFileBatches.first?.accountID == account.id,
               statementFingerprints.count == ordered.count, statementFingerprints.isSubset(of: existingFingerprints) {
                openingBalanceRows = try verifiedRepeat(
                    statement, fingerprints: ordered, bank: bank, account: account,
                    transactions: bank.usesPostingDatesForBalance ? postingPeriodRows : accountHistory,
                    previousFileBatches: previousFileBatches,
                    checkCancellation: checkCancellation
                )
                if openingBalanceRows != nil { proposedOpeningBalance = statement.openingBalance }
            }
        } else if updatesOpeningBalance, overlapsHistory || !skipped.isEmpty || !usedPostingIDs.isEmpty {
            proposedOpeningBalance = account.openingBalance
            account.openingBalance = originalOpeningBalance
            updatesOpeningBalance = false
        }

        // Ручная категория должна вывести строку из поиска до распределения встречных
        // операций. Снятие отметки уже после поиска лишило бы соседнюю строку её пары.
        if !manualCategories.isEmpty {
            for index in imported.indices {
                try checkCancellation?()
                guard let categoryID = manualCategories[imported[index].id], imported[index].kind != .transfer else { continue }
                imported[index].categoryID = categoryID
                imported[index].categoryLocked = true
            }
        }

        // Снятие наличных: один кошелёк на валюту на весь импорт.
        var wallets: [Currency: Account] = [:]
        let cash = CashWithdrawals.pair(imported, wallet: { currency in
            if let wallet = wallets[currency] { return wallet.id }
            let wallet = CashWithdrawals.wallet(
                for: currency, among: existingAccounts, deletedIDs: deletedAccountIDs, name: walletName, now: now
            )
            wallets[currency] = wallet
            return wallet.id
        }, now: now)
        let excludedIDs = Set(excludedLinks.map(\.id))
        var links: [ImportLink] = []
        var newTransactions = cash.transactions
        var walletTransactions: [FinanceTransaction] = []
        for side in cash.walletTransactions {
            try checkCancellation?()
            guard let pairID = side.transferPairID,
                  let index = newTransactions.firstIndex(where: { $0.transferPairID == pairID })
            else { continue }
            let source = newTransactions[index]
            let excluded = excludedIDs.contains(pairID)
            links.append(ImportLink(
                id: pairID,
                kind: .cash,
                outgoing: source.amount.isNegative ? source : side,
                incoming: source.amount.isNegative ? side : source,
                isExcluded: excluded
            ))
            if excluded {
                newTransactions[index] = imported[index]
            } else {
                walletTransactions.append(side)
            }
        }
        let usedWallets = Set(walletTransactions.map(\.accountID))
        let existingIDs = Set(existingAccounts.map(\.id))
        let newWallets = wallets.values
            .filter { usedWallets.contains($0.id) && !existingIDs.contains($0.id) }
            .sorted { $0.currency.code < $1.currency.code }

        // Переводы: новые строки между собой и с уже сохранёнными операциями.
        let importedIDs = Set(newTransactions.map(\.id))
        let saved = recentTransactions.filter { !importedIDs.contains($0.id) }
        let pool = newTransactions + saved
        let byID = Dictionary(pool.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Если новая строка временно пропущена или её уже заняла другая партия,
        // нельзя восстановить переключатель из истории по одному совпадению ID.
        let excludedSides = excludedLinks.flatMap { [$0.outgoing, $0.incoming] }
        let missing = Set(excludedSides.lazy.filter { $0.importBatchID == batchID }.map(\.id)).subtracting(importedIDs)
        for link in excludedLinks where link.kind == .transfer {
            guard !missing.contains(link.outgoing.id), !missing.contains(link.incoming.id),
                  let outgoing = byID[link.outgoing.id], let incoming = byID[link.incoming.id] else { continue }
            links.append(ImportLink(id: link.id, kind: .transfer, outgoing: outgoing, incoming: incoming, isExcluded: true))
        }
        // Состав исключений определяют решения, даже если зачёт повтора временно
        // скрыл переключатель. Новые строки при пересчёте получают новые метки
        // времени, поэтому их ищем по ID. Сохранённые стороны сверяем целиком.
        let unlinked = Set(excludedSides.map(\.id)).union(unavailableCategories).intersection(importedIDs)
        let excludedSaved = Set(excludedSides.filter { !importedIDs.contains($0.id) && byID[$0.id] == $0 })
        var transferCandidates = try TransferMatcher.candidates(
            in: pool, excluding: excludedSaved.union(unlinked.union(missing).compactMap { byID[$0] }),
            checkCancellation: checkCancellation
        )
        let deferred = deferredCategoryIDs.intersection(importedIDs)
        var accepted: [TransferMatcher.Pair]
        while true {
            // Старые операции конкурируют с новыми, но между собой их не связываем.
            accepted = try TransferMatcher.pairs(among: transferCandidates, checkCancellation: checkCancellation)
                .filter { importedIDs.contains($0.outgoing) || importedIDs.contains($0.incoming) }
            guard !deferred.isEmpty else { break }
            // Свободной строке вернётся ручная категория. До показа соседних пар
            // исключаем такие строки так же, как при записи. Каждый следующий
            // проход убирает хотя бы одного кандидата и не возвращает выбывших.
            let paired = Set(accepted.flatMap { [$0.outgoing, $0.incoming] })
            let count = transferCandidates.count
            transferCandidates.removeAll { deferred.contains($0.id) && !paired.contains($0.id) }
            if transferCandidates.count == count { break }
        }
        try checkCancellation?()
        for pair in accepted {
            guard let outgoing = byID[pair.outgoing], let incoming = byID[pair.incoming] else { continue }
            links.append(ImportLink(
                id: pair.id, kind: .transfer, outgoing: outgoing, incoming: incoming,
                isExcluded: false
            ))
        }
        let applied = TransferMatcher.apply(accepted, to: pool, now: now)
        // Перевод на свой счёт, вторая сторона которого в импорт не попала: тоже не расход.
        // У снятой или распавшейся пары ручная категория имеет приоритет
        // перед автоматической отметкой перевода без встречной операции.
        newTransactions = applied.prefix(newTransactions.count).map { transaction in
            if unlinked.contains(transaction.id) || deferredCategoryIDs.contains(transaction.id) { return transaction }
            return OwnTransfers.marked(transaction)
        }
        let updatedTransactions = zip(saved, applied.dropFirst(newTransactions.count))
            .filter { original, updated in original.transferPairID != updated.transferPairID }
            .map(\.1)

        var snapshot = ImportSnapshot(
            account: existingAccount, fingerprints: existingFingerprints, earliest: earliestTransactionDate,
            relatedAccounts: Set(existingAccounts.filter {
                usedWallets.contains($0.id) || (isNewAccount && $0.bankID == account.bankID && $0.currency == account.currency)
            }),
            supersededHolds: Array(holds.replaced.values) + holds.cancelled,
            confirmedPostings: confirmedPostings, usedPostingIDs: usedPostingIDs,
            openingBalanceRows: openingBalanceRows, usesPostingDatesForBalance: bank.usesPostingDatesForBalance
        )
        if !accepted.isEmpty || !excludedSaved.isEmpty, let first = statement.rows.min(by: { $0.bookedAt < $1.bookedAt }),
           let last = statement.rows.max(by: { $0.bookedAt < $1.bookedAt }) {
            let pairIDs = Set(accepted.map(\.id))
            snapshot.transfers = TransferMatcher.Snapshot(
                interval: TransferMatcher.searchInterval(first: first.bookedAt, last: last.bookedAt),
                imported: transferCandidates.filter { importedIDs.contains($0.id) },
                saved: transferCandidates.filter { !importedIDs.contains($0.id) },
                excludedSaved: excludedSaved,
                pairs: Set(accepted),
                inserted: Set(newTransactions.filter { $0.transferPairID.map(pairIDs.contains) == true }),
                links: Set(updatedTransactions.compactMap(TransferLink.init))
            )
        }

        var plan = ImportPlan(
            statement: statement,
            bank: bank,
            account: account,
            snapshot: snapshot,
            isNewAccount: isNewAccount,
            batchID: batchID,
            newTransactions: newTransactions,
            walletTransactions: walletTransactions,
            newWallets: newWallets,
            updatedTransactions: updatedTransactions,
            duplicates: split.duplicates.count + holds.alreadyPosted.count,
            postingCandidates: candidates,
            statementFingerprints: statementFingerprints,
            excludedPostings: skipped,
            proposedOpeningBalance: proposedOpeningBalance,
            links: links.sorted { $0.outgoing.bookedAt > $1.outgoing.bookedAt },
            updatesOpeningBalance: updatesOpeningBalance,
            previousOpeningBalance: updatesOpeningBalance ? originalOpeningBalance : nil,
            mayMissPeriod: updatesOpeningBalance
                && mayMissPeriod(statement: statement, earliestTransactionDate: earliestTransactionDate),
            replacedHolds: imported.compactMap { holds.replaced[$0.id] },
            replacedHoldByTransactionID: holds.replaced,
            cancelledHolds: holds.cancelled
        )
        plan.snapshot.holdBatches = evidence.batches
        if let review, let first = review.rows.map(\.posted.bookedAt).min(),
           let last = review.rows.map(\.posted.bookedAt).max() {
            let interval = DateInterval(start: first.addingTimeInterval(-HoldMatcher.window),
                                        end: last.addingTimeInterval(HoldMatcher.window + 1))
            let pending = Set(accountHistory.filter {
                $0.deletedAt == nil && $0.isPending && $0.bookedAt >= interval.start && $0.bookedAt < interval.end
            })
            plan.holdReview = review
            plan.snapshot.holdWindow = ImportSnapshot.HoldWindow(
                interval: interval, pending: pending,
                postings: Set(review.choices.keys).subtracting(skipped.map(\.id)),
                ready: review.choices == holdDecisions && !review.needsMoreChoices
            )
        }
        return plan
    }

    /// Сверяет обе суммы банка и все проведённые операции периода один к одному.
    /// Отпечаток сохраняется при удалении и может содержать только номер банка.
    /// Сверяем дату, сумму в валюте счёта и исходную сумму, в том числе у переводов.
    /// Используем исходные отпечатки в порядке строк. Архивный холд не входит в снимок
    /// и не заменяет отсутствующее проведение. Для банка с оборотами по проведению
    /// хранилище уже отобрало период. Сверяем обе даты, в отпечатке есть только покупка.
    /// Для счёта без банка и выписок с разными масками карты и договора проверяем
    /// источник по истории именно этого файла. Подбор по маске для таких выписок отключён.
    /// Обе суммы и операции должны допускать восстановление из резервной копии.
    private static func verifiedRepeat(
        _ statement: ParsedStatement, fingerprints: [String], bank: BankInfo, account: Account,
        transactions: [FinanceTransaction], previousFileBatches: [ImportBatch],
        checkCancellation: (() throws -> Void)?
    ) rethrows -> Set<FinanceTransaction>? {
        let requiresSource = account.bankID == nil || bank.hasOverlappingFormats
        guard !statement.rows.isEmpty, fingerprints.count == statement.rows.count,
              statement.warnings.isEmpty, let period = statement.period,
              account.kind != .cash, account.deletedAt == nil,
              statement.accountHint.currency == nil || statement.accountHint.currency == account.currency,
              account.bankID == nil || account.bankID == bank.id,
              requiresSource || matchAccount(for: statement.accountHint, bank: bank, among: [account]) != nil,
              Money.canStore(account.openingBalance.minorUnits),
              let opening = statement.openingBalance, opening.currency == account.currency, Money.canStore(opening.minorUnits),
              let closing = statement.closingBalance, closing.currency == account.currency, Money.canStore(closing.minorUnits)
        else { return nil }

        var saved: [String: FinanceTransaction] = [:]
        for transaction in transactions where transaction.accountID == account.id {
            try checkCancellation?()
            if !bank.usesPostingDatesForBalance, !period.contains(transaction.bookedAt) { continue }
            if transaction.deletedAt != nil, transaction.isPending, transaction.supersededByBatchID != nil { continue }
            guard transaction.deletedAt == nil, !transaction.isPending, transaction.source == .imported,
                  let fingerprint = transaction.fingerprint, saved.updateValue(transaction, forKey: fingerprint) == nil
            else { return nil }
        }
        guard saved.count == statement.rows.count else { return nil }

        var balance = Int128(opening.minorUnits)
        for (row, fingerprint) in zip(statement.rows, fingerprints) {
            try checkCancellation?()
            guard !row.isPending, !row.amount.isZero, row.amount.currency == account.currency,
                  Money.canStore(row.amount.minorUnits), Money.canStore(row.originalAmount?.minorUnits),
                  let transaction = saved[fingerprint], transaction.bookedAt == row.bookedAt,
                  !bank.usesPostingDatesForBalance || transaction.postedAt == row.postedAt,
                  transaction.amount == row.amount, transaction.originalAmount == row.originalAmount
            else { return nil }
            balance += Int128(row.amount.minorUnits)
        }
        guard balance == Int128(closing.minorUnits) else { return nil }
        let rows = Set(saved.values)
        if requiresSource, !ImportBatch.confirmsSource(
            in: previousFileBatches, bankName: bank.name, accountID: account.id, rows: rows
        ) { return nil }
        return rows
    }

    /// Проверяет полноту проведённых оборотов в валюте счёта отдельно от сверки холдов.
    /// При предупреждениях допускаем только пояснения к учтённым суммам и разделам
    /// вне оборотов счёта. Тогда оба остатка банка должны сойтись до копейки.
    /// Зачисления, списания и комиссии сверяет парсер по исходным колонкам выписки.
    /// Пропуск строки или расхождение в любой из колонок запрещают замену даже при
    /// совпадении остатков. По разнице остатков нельзя обнаружить две встречные операции.
    private static func hasCompletePostings(_ statement: ParsedStatement, currency: Currency) -> Bool {
        guard let period = statement.period else { return false }
        for warning in statement.warnings {
            switch warning.reason {
            case .settledOverdraft, .outstandingOverdraft, .principalRepayment,
                 .commission, .blockedAmounts, .otherCurrencies:
                continue
            default:
                return false
            }
        }
        var turnover: Int128 = 0
        for row in statement.rows {
            guard !row.isPending, let postedAt = row.postedAt, period.contains(postedAt),
                  row.amount.currency == currency else { return false }
            turnover += Int128(row.amount.minorUnits)
        }
        guard let opening = statement.openingBalance, let closing = statement.closingBalance else {
            return statement.warnings.isEmpty
        }
        return opening.currency == currency && closing.currency == currency
            && Int128(opening.minorUnits) + turnover == Int128(closing.minorUnits)
    }

    /// Начальная сумма применима, только если период охватывает начало истории
    /// либо полностью предшествует ему. Для оборотов по проведению требуем полный
    /// набор проводок внутри явного периода. Дата покупки не доказывает период.
    /// После сверки повторов план может оставить замену только как предложение.
    private static func updateOpeningBalance(
        of account: inout Account, from statement: ParsedStatement, bank: BankInfo, earliestTransactionDate: Date?
    ) -> Bool {
        if bank.usesPostingDatesForBalance {
            guard account.bankID == nil || account.bankID == bank.id,
                  hasCompletePostings(statement, currency: account.currency)
            else { return false }
        }
        guard let opening = openingBalance(of: statement, currency: account.currency),
              let start = statement.period?.start ?? statement.rows.map(\.bookedAt).min(),
              opening != account.openingBalance
        else { return false }
        if let earliestTransactionDate, earliestTransactionDate < start { return false }
        account.openingBalance = opening
        return true
    }

    /// Сколько дней без операций между выписками ещё считаем обычной паузой, а не пропущенным периодом.
    static let historyGap: TimeInterval = 7 * 86_400

    static func mayMissPeriod(statement: ParsedStatement, earliestTransactionDate: Date?) -> Bool {
        guard let earliestTransactionDate,
              let end = statement.period?.end ?? statement.rows.map(\.bookedAt).max()
        else { return false }
        return earliestTransactionDate.timeIntervalSince(end) > historyGap
    }

    private static func lastDigits(_ text: String) -> String {
        String(text.filter(\.isNumber).suffix(4))
    }
}
