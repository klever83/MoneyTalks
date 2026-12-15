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
    public let snapshot: ImportSnapshot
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
    /// Те же операции как точечные обновления для базы.
    public var transferLinks: [TransferLink] {
        updatedTransactions.compactMap { transaction in
            transaction.transferPairID.map { TransferLink(transactionID: transaction.id, pairID: $0) }
        }
    }
    /// Строки, которые уже импортированы раньше (и холды, уже сохранённые проведёнными).
    public var duplicates: Int
    /// Строки для сверки до применения решений и поиска переводов.
    package let postingCandidates: [FinanceTransaction]
    /// Все отпечатки документа с учётом номера повтора, включая точные дубли.
    package let statementFingerprints: Set<String>
    /// Явно исключённые строки. Их отпечатки сохраняются отдельно от платежей.
    package let excludedPostings: [FinanceTransaction]
    /// Альтернативный остаток для частичного пересечения. В запись он попадает
    /// только вместе с явным согласием на замену текущего начального остатка.
    package let proposedOpeningBalance: Money?

    /// Начальный остаток и данные для отката меняются вместе, иначе отмена
    /// партии могла бы вернуть сумму, которой на счёте до импорта не было.
    package mutating func useProposedOpeningBalance(_ enabled: Bool) {
        guard let original = snapshot.account, let proposedOpeningBalance else { return }
        account.openingBalance = enabled ? proposedOpeningBalance : original.openingBalance
        updatesOpeningBalance = enabled
        previousOpeningBalance = enabled ? original.openingBalance : nil
    }

    public var links: [ImportLink]
    /// Начальный остаток существующего счёта заменяется остатком из выписки
    /// (выписка начинается не позже первой операции счёта).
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
    /// Холды, которые удаляет импорт: откат партии их вернёт.
    public var supersededHolds: [FinanceTransaction.ID] { (replacedHolds + cancelledHolds).map(\.id) }

    /// Даже без новых платежей партия может запомнить решение или снять старый холд.
    public var hasChanges: Bool {
        !newTransactions.isEmpty || !cancelledHolds.isEmpty || !excludedPostings.isEmpty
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
    /// начальный восстанавливается вычитанием операций. Без остатков в выписке — `nil` (ноль).
    static func openingBalance(of statement: ParsedStatement, currency: Currency) -> Money? {
        if let opening = statement.openingBalance, opening.currency == currency {
            return opening
        }
        guard let closing = statement.closingBalance, closing.currency == currency else { return nil }
        let turnover = statement.rows
            .filter { $0.amount.currency == currency }
            .reduce(Int64(0)) { $0 + $1.amount.minorUnits }
        return Money(minorUnits: closing.minorUnits - turnover, currency: currency)
    }

    /// Строит превью и снимок, по которому хранилище проверит актуальность плана.
    ///
    /// Отпечаток определяет идентичность строки при повторном импорте. Ключ продавца
    /// для этого не подходит — за один день возможны несколько одинаковых покупок.
    /// При пересчёте превью передайте тот же `batchID` и снятые пользователем связи.
    ///
    /// - Parameters:
    ///   - existingFingerprints: все собственные отпечатки счёта, включая удалённые пользователем строки.
    ///     Ограничение периодом выписки нарушит проверку снимка при сохранении.
    ///   - confirmedPostings: ранее подтверждённые описания тех же платежей из других выписок.
    ///   - existingAccounts: все счета приложения (для кошельков наличных).
    ///   - earliestTransactionDate: дата самой ранней неудалённой операции выбранного счёта,
    ///     `nil`, если операций нет. Нужна, чтобы взять начальный остаток из более ранней выписки.
    ///   - deletedAccountIDs: удалённые счета: их идентификаторы новым кошелькам не достаются.
    ///   - recentTransactions: сохранённые операции всех счетов за период выписки с запасом
    ///     в окно поиска переводов: с ними ищутся пары для новых строк.
    ///   - accountTransactions: сохранённые операции счёта с запасом `HoldMatcher.window`.
    ///     На совпавшее проведение до поиска пар переносятся заметка, закреплённая
    ///     категория и явное решение пользователя о переводе с исходного холда.
    ///   - walletName: имя для нового кошелька наличных (локализованное).
    ///   - excludedLinks: связи, которые пользователь снял в превью.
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
        walletName: String,
        excludedLinks: Set<UUID> = [],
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
                of: &account, from: statement, earliestTransactionDate: earliestTransactionDate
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
        let split = try ImportDeduplicator.resolve(
            statement.rows, accountID: account.id, existing: existing,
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
        let holds = try HoldMatcher.resolve(
            new: split.previousStatus.isEmpty ? imported : imported.map(split.forHoldMatching),
            existing: accountHistory,
            statementFingerprints: split.fingerprints,
            period: statement.period,
            incomplete: incomplete || split.deferredCount > 0,
            exactOnly: exactOnly, checkCancellation: checkCancellation
        )
        try checkCancellation?()
        imported.removeAll { holds.alreadyPosted.contains($0.id) }
        var statement = statement
        let deferredCount = holds.deferred.count + split.deferredCount
        if deferredCount > 0 {
            // До полной выписки не списываем сумму второй раз и не удаляем старый холд.
            // Отложенные строки не получают отпечатка и доступны при повторном импорте.
            imported.removeAll { holds.deferred.contains($0.id) }
            let reason: ParseWarning.Reason = split.deferredCount > 0
                ? .deferredTransactions(count: deferredCount)
                : .deferredHolds(count: deferredCount)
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

        // Только подтверждённая пара в этой выписке требует отдельного согласия.
        // Обычная более ранняя выписка с точным дублем должна обновить остаток.
        var proposedOpeningBalance: Money?
        if bank.hasOverlappingFormats, updatesOpeningBalance, !skipped.isEmpty || !usedPostingIDs.isEmpty {
            if !imported.isEmpty { proposedOpeningBalance = account.openingBalance }
            account.openingBalance = originalOpeningBalance
            updatesOpeningBalance = false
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
        var links: [ImportLink] = []
        var newTransactions = cash.transactions
        var walletTransactions: [FinanceTransaction] = []
        for side in cash.walletTransactions {
            try checkCancellation?()
            guard let pairID = side.transferPairID,
                  let index = newTransactions.firstIndex(where: { $0.transferPairID == pairID })
            else { continue }
            let source = newTransactions[index]
            let excluded = excludedLinks.contains(pairID)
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
        // Пары только с участием новых строк: старые операции между собой этот импорт не трогает.
        let pairs = try TransferMatcher.pairs(in: pool, checkCancellation: checkCancellation)
            .filter { importedIDs.contains($0.outgoing) || importedIDs.contains($0.incoming) }
        try checkCancellation?()
        let byID = Dictionary(pool.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for pair in pairs {
            guard let outgoing = byID[pair.outgoing], let incoming = byID[pair.incoming] else { continue }
            links.append(ImportLink(
                id: pair.id, kind: .transfer, outgoing: outgoing, incoming: incoming,
                isExcluded: excludedLinks.contains(pair.id)
            ))
        }
        let applied = TransferMatcher.apply(pairs.filter { !excludedLinks.contains($0.id) }, to: pool, now: now)
        // Перевод на свой счёт, вторая сторона которого в импорт не попала: тоже не расход.
        // Стороны связи, снятой пользователем в превью, остаются как есть.
        let unlinked = Set(links.filter(\.isExcluded).flatMap { [$0.outgoing.id, $0.incoming.id] })
        newTransactions = applied.prefix(newTransactions.count).map { transaction in
            unlinked.contains(transaction.id) ? transaction : OwnTransfers.marked(transaction)
        }
        let updatedTransactions = zip(saved, applied.dropFirst(newTransactions.count))
            .filter { original, updated in original.transferPairID != updated.transferPairID }
            .map(\.1)

        return ImportPlan(
            statement: statement,
            bank: bank,
            account: account,
            snapshot: ImportSnapshot(
                account: existingAccount, fingerprints: existingFingerprints, earliest: earliestTransactionDate,
                relatedAccounts: Set(existingAccounts.filter {
                    usedWallets.contains($0.id) || (isNewAccount && $0.bankID == account.bankID && $0.currency == account.currency)
                }),
                supersededHolds: Array(holds.replaced.values) + holds.cancelled,
                confirmedPostings: confirmedPostings, usedPostingIDs: usedPostingIDs
            ),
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
    }

    /// Выписка за период, начинающийся не позже первой операции счёта, знает остаток на начало
    /// всей истории счёта: её начальный остаток становится начальным остатком счёта.
    /// Так более ранняя выписка, импортированная после поздней, не задваивает остаток.
    /// При пересечении периодов дубли отсеивает дедупликация, и остаток по-прежнему сходится.
    /// Если раньше периода есть операции (например, ручные), остаток не трогается.
    static func updateOpeningBalance(
        of account: inout Account, from statement: ParsedStatement, earliestTransactionDate: Date?
    ) -> Bool {
        // Как у нового счёта: если банк дал только конечный остаток, начальный восстанавливается.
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
