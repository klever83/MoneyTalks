import Domain
import Foundation
import StatementImport
import Testing

@Suite("План импорта")
struct ImportPlannerTests {
    let bank = BankInfo(id: "by.test", name: "Тестбанк", country: "BY")
    let start = Date(timeIntervalSince1970: 1_790_000_000)

    func row(_ minorUnits: Int64, _ description: String, hours: Double = 0, mcc: Int? = nil) -> ParsedRow {
        ParsedRow(
            bookedAt: start.addingTimeInterval(hours * 3_600),
            amount: Money(minorUnits: minorUnits, currency: .byn),
            description: description,
            mcc: mcc
        )
    }

    var statement: ParsedStatement {
        ParsedStatement(
            accountHint: AccountHint(maskedNumber: "4321", currency: .byn),
            rows: [
                row(-1_250, "Retail BLR MINSK SHOP", mcc: 5411),
                row(-10_000, "ATM BLR MINSK ATM 1", hours: 1),
                row(-50_000, "CH Debit BLR MINSK P2P SDBO", hours: 2),
                row(-300, "Retail BLR MINSK COFFEE", hours: 3),
            ]
        )
    }

    @Test("Неполная выписка не добавляет третье списание между двумя одинаковыми холдами")
    func ambiguousIncomplete() throws {
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let payment = row(-500, "SHOP", hours: 11)
        let holds = [10.0, 12.0].map { hour in
            FinanceTransaction(accountID: account.id, bookedAt: start.addingTimeInterval(hour * 3_600),
                               amount: payment.amount, merchantRaw: "SHOP", source: .imported, isPending: true)
        }
        let input = ParsedStatement(accountHint: AccountHint(currency: .byn),
                                    rows: [payment, row(-700, "CAFE", hours: 13)],
                                    warnings: [.init(line: 3, reason: .invalidDate(number: 1, value: "30.02.2026"))])
        let plan = ImportPlanner.plan(
            statement: input, bank: bank, account: account, isNewAccount: false,
            existingFingerprints: [], existingAccounts: [account], earliestTransactionDate: start,
            recentTransactions: [], accountTransactions: holds, walletName: "Наличные"
        )
        #expect(plan.newTransactions.map(\.merchantRaw) == ["CAFE"])
        #expect(plan.duplicates == 0 && plan.supersededHolds.isEmpty)
        #expect(plan.snapshot.supersededHolds.isEmpty)
        #expect(plan.statement.warnings.last?.reason == .deferredHolds(count: 1))
    }

    @Test("При одних дублях можно подтвердить отмену старого холда, пустой повтор не сохраняется")
    func onlyCancelledHold() {
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let payment = row(-250, "SHOP", hours: 24)
        let statement = ParsedStatement(accountHint: AccountHint(currency: .byn),
            period: DateInterval(start: start, duration: 40 * 86_400),
            openingBalance: Money(minorUnits: 1_000, currency: .byn),
            closingBalance: Money(minorUnits: 750, currency: .byn), rows: [payment])
        let old = FinanceTransaction(accountID: account.id, bookedAt: start, amount: payment.amount,
                                     merchantRaw: "CAFE", source: .imported, isPending: true)
        func plan(_ holds: [FinanceTransaction], incomplete: Bool = false) -> ImportPlan {
            var input = statement
            input.warnings = [ParseWarning(reason: .pendingTransactions(count: 1, earliest: start), isInformational: true)]
            if incomplete { input.warnings.append(ParseWarning(line: 2, reason: .unreadableAmount)) }
            return ImportPlanner.plan(
                statement: input, bank: bank, account: account, isNewAccount: false,
                existingFingerprints: [ImportDeduplicator.fingerprint(for: payment, accountID: account.id, occurrence: 0)],
                existingAccounts: [account], earliestTransactionDate: start,
                recentTransactions: [], accountTransactions: holds, walletName: "Наличные"
            )
        }
        let result = plan([old])
        #expect(result.newTransactions.isEmpty && result.hasChanges)
        #expect(result.supersededHolds == [old.id])
        #expect(result.proposedOpeningBalance == nil && !result.updatesOpeningBalance && result.accountsToSave.isEmpty)
        #expect(!plan([]).hasChanges)
        let incomplete = plan([old], incomplete: true)
        #expect(incomplete.cancelledHolds.isEmpty && !incomplete.hasChanges)
    }

    @Test("Счёт находится по банку, валюте и последним цифрам")
    func matchesAccount() {
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "by.test", maskedNumber: "•• 4321")
        let other = Account(name: "Другая", kind: .card, currency: .byn, bankID: "by.test", maskedNumber: "•• 1111")
        let foreign = Account(name: "Чужой банк", kind: .card, currency: .byn, bankID: "by.other", maskedNumber: "•• 4321")
        let hint = AccountHint(maskedNumber: "4321", currency: .byn)
        #expect(ImportPlanner.matchAccount(for: hint, bank: bank, among: [foreign, other, card])?.id == card.id)
        #expect(ImportPlanner.matchAccount(for: AccountHint(maskedNumber: "9999", currency: .byn), bank: bank, among: [card]) == nil)
        // Без цифр подходит единственный счёт банка в этой валюте, а из двух не выбираем.
        #expect(ImportPlanner.matchAccount(for: AccountHint(currency: .byn), bank: bank, among: [card])?.id == card.id)
        #expect(ImportPlanner.matchAccount(for: AccountHint(currency: .byn), bank: bank, among: [card, other]) == nil)
    }

    @Test("Совпадение последних цифр не выбирает первый счёт и не смешивает форматы")
    func ambiguousAccountHint() {
        let a = Account(name: "А", kind: .card, currency: .byn, bankID: bank.id, maskedNumber: "•• 4321")
        let b = Account(name: "Б", kind: .current, currency: .byn, bankID: bank.id, maskedNumber: "4321")
        var hint = AccountHint(maskedNumber: "4321", currency: .byn)
        #expect(ImportPlanner.matchAccount(for: hint, bank: bank, among: [a, b]) == nil)
        #expect(ImportPlanner.matchAccount(for: hint, bank: bank, among: [b, a]) == nil)
        hint.source = .account
        #expect(ImportPlanner.matchAccount(for: hint, bank: bank, among: [a]) == nil)
        let statement = ParsedStatement(accountHint: hint, rows: [row(-100, "Чай")])
        #expect(statement.accountKey(for: bank) == nil)
        let overlapping = BankInfo(id: bank.id, name: bank.name, country: "BY", hasOverlappingFormats: true)
        #expect(statement.accountKey(for: overlapping)?.source == .account)
        let mixed = ParsedStatement(accountHint: hint, rows: [row(-100, "Чай"),
            ParsedRow(bookedAt: .now, amount: .zero(.usd), description: "Другая валюта")])
        #expect(mixed.accountKey(for: overlapping) == nil)
    }

    @Test("Новый счёт по выписке: банк и последние цифры карты")
    func proposesAccount() {
        let account = ImportPlanner.proposedAccount(for: statement, bank: bank)
        #expect(account.name == "Тестбанк •• 4321")
        #expect(account.kind == .card && account.currency == .byn)
        #expect(account.bankID == "by.test" && account.maskedNumber == "•• 4321")
        #expect(account.openingBalance == .zero(.byn))
    }

    @Test("Начальный остаток нового счёта берётся из выписки или восстанавливается по конечному")
    func proposedOpeningBalance() {
        var statement = statement
        statement.openingBalance = Money(minorUnits: 100_000, currency: .byn)
        statement.closingBalance = Money(minorUnits: 38_450, currency: .byn)
        #expect(ImportPlanner.proposedAccount(for: statement, bank: bank).openingBalance.minorUnits == 100_000)

        // Только конечный остаток: 384,50 + 1 250 + 10 000 + 50 000 + 300 копеек оборота.
        statement.openingBalance = nil
        #expect(ImportPlanner.proposedAccount(for: statement, bank: bank).openingBalance.minorUnits == 100_000)

        // Остаток в другой валюте не подставляется.
        statement.closingBalance = Money(minorUnits: 38_450, currency: .usd)
        #expect(ImportPlanner.proposedAccount(for: statement, bank: bank).openingBalance == .zero(.byn))
    }

    @Test("Оборот может на время выйти за Int64, вычисленный остаток должен допускать хранение")
    func wideTurnover() {
        var input = statement
        input.closingBalance = Money(minorUnits: .max - 1, currency: .byn)
        input.rows = [row(.max, "A"), row(1, "B"), row(-1, "C")]
        #expect(ImportPlanner.proposedAccount(for: input, bank: bank).openingBalance.minorUnits == -1)
        input.rows = [row(-2, "D")]
        #expect(ImportPlanner.proposedAccount(for: input, bank: bank).openingBalance == .zero(.byn))
        input.closingBalance = Money(minorUnits: .min + 1, currency: .byn)
        input.rows = [row(1, "E")]
        #expect(ImportPlanner.proposedAccount(for: input, bank: bank).openingBalance == .zero(.byn))
    }

    func plan(
        account: Account, existingAccounts: [Account] = [], saved: [FinanceTransaction] = [],
        fingerprints: Set<String> = [], excluded: [ImportLink] = []
    ) -> ImportPlan {
        ImportPlanner.plan(
            statement: statement, bank: bank, account: account, isNewAccount: true,
            existingFingerprints: fingerprints, existingAccounts: existingAccounts, earliestTransactionDate: nil,
            recentTransactions: saved, walletName: "Наличные", excludedLinks: excluded
        )
    }

    @Test("Дата проведения сохраняется при пересчёте превью и не меняет отпечаток")
    func postedAt() throws {
        var statement = statement
        let account = ImportPlanner.proposedAccount(for: statement, bank: bank)
        let original = plan(account: account)
        let cash = try #require(original.links.first { $0.kind == .cash })
        let posted = start.addingTimeInterval(86_400)
        statement.rows[1].postedAt = posted
        let recalculated = ImportPlanner.plan(
            statement: statement, bank: bank, account: account, isNewAccount: true,
            existingFingerprints: [], existingAccounts: [], earliestTransactionDate: nil,
            recentTransactions: [], walletName: "Наличные", excludedLinks: [cash]
        )
        #expect(recalculated.newTransactions.map(\.postedAt) == [nil, posted, nil, nil])
        #expect(recalculated.newTransactions.map(\.bookedAt) == original.newTransactions.map(\.bookedAt))
        #expect(recalculated.newTransactions.map(\.fingerprint) == original.newTransactions.map(\.fingerprint))
        #expect(recalculated.walletTransactions.isEmpty)
    }

    @Test("Последовательный импорт покупки валюты и своего перевода даёт одну пару в обоих порядках")
    func sequentialCurrencyExchange() throws {
        let rubles = Account(name: "Рубли", kind: .card, currency: .byn)
        let dollars = Account(name: "Доллары", kind: .card, currency: .usd)
        var debit = row(-30_000, "Payment From Client Contract")
        debit.originalAmount = Money(minorUnits: -10_000, currency: .usd)
        let credit = ParsedRow(bookedAt: start, amount: Money(minorUnits: 10_000, currency: .usd),
                               description: "Перевод между своими счетами")
        func importRow(_ row: ParsedRow, into account: Account, saved: [FinanceTransaction]) -> ImportPlan {
            ImportPlanner.plan(statement: ParsedStatement(accountHint: AccountHint(currency: account.currency), rows: [row]),
                               bank: bank, account: account, isNewAccount: false, existingFingerprints: [],
                               existingAccounts: [rubles, dollars], earliestTransactionDate: nil, recentTransactions: saved,
                               walletName: "Наличные")
        }
        for description in ["Payment From Client Contract", "Перевод"] {
            debit.description = description
            var pairIDs = Set<UUID>()
            for (first, a, second, b) in [(debit, rubles, credit, dollars), (credit, dollars, debit, rubles)] {
                let previous = importRow(first, into: a, saved: []).newTransactions
                #expect(previous.first?.transferPairID == nil)
                let current = importRow(second, into: b, saved: previous)
                let pairID = try #require(current.newTransactions.first?.transferPairID)
                #expect(current.updatedTransactions.first?.transferPairID == pairID)
                pairIDs.insert(pairID)
            }
            #expect(pairIDs.count == 1)
        }
        let third = Account(name: "Другой счёт", kind: .card, currency: .usd)
        for text in ["Перевод P2P", "Перевод между счетами физических лиц"] {
            let p2p = ParsedRow(bookedAt: start, amount: Money(minorUnits: -10_000, currency: .usd), description: text)
            debit.description = "Payment From Client Contract"
            for order in [[(debit, rubles), (p2p, third), (credit, dollars)],
                          [(credit, dollars), (p2p, third), (debit, rubles)]] {
                var saved: [FinanceTransaction] = []
                for (row, account) in order {
                    let plan = importRow(row, into: account, saved: saved)
                    #expect(plan.links.isEmpty && plan.updatedTransactions.isEmpty)
                    saved += plan.newTransactions
                }
            }
        }
    }

    @Test("Дубли, снятие наличных и перевод на другой счёт")
    func plansImport() throws {
        let account = ImportPlanner.proposedAccount(for: statement, bank: bank)
        let usdCard = Account.ID()
        let income = FinanceTransaction(
            accountID: usdCard, bookedAt: start.addingTimeInterval(2 * 3_600),
            amount: Money(minorUnits: 50_000, currency: .byn), merchantRaw: "CH Payment BLR MINSK P2P SDBO", source: .imported
        )
        let duplicate = ImportDeduplicator.fingerprints(for: statement.rows, accountID: account.id)[3]
        let plan = plan(account: account, saved: [income], fingerprints: [duplicate])

        #expect(plan.duplicates == 1)
        #expect(plan.newTransactions.map(\.kind) == [.expense, .transfer, .transfer])
        #expect(plan.walletTransactions.count == 1)
        #expect(plan.newWallets.map(\.kind) == [.cash])
        #expect(plan.walletTransactions.first?.accountID == plan.newWallets.first?.id)
        #expect(plan.updatedTransactions.map(\.id) == [income.id])
        #expect(plan.updatedTransactions.first?.transferPairID == plan.newTransactions[2].transferPairID)
        #expect(Set(plan.links.map(\.kind)) == [.cash, .transfer])
        #expect(plan.accountsToSave.count == 2)
        // Сохранённая сторона перевода обновляется точечно, а не перезаписывается целиком.
        #expect(plan.transactionsToSave.count == 4)
        let pairID = try #require(plan.newTransactions[2].transferPairID)
        #expect(plan.transferLinks == [TransferLink(transactionID: income.id, pairID: pairID)])
    }

    @Test("Перевод на свой счёт без второй стороны в импорте становится переводом без пары")
    func ownTransferWithoutPair() {
        var statement = statement
        statement.rows.append(row(-1_900_000, "Перевод с продажей валюты по списку ПДПП между счетами клиента", hours: 4))
        let account = ImportPlanner.proposedAccount(for: statement, bank: bank)
        let plan = ImportPlanner.plan(
            statement: statement, bank: bank, account: account, isNewAccount: true,
            existingFingerprints: [], existingAccounts: [], earliestTransactionDate: nil,
            recentTransactions: [], walletName: "Наличные", excludedLinks: []
        )
        let own = plan.newTransactions.last
        #expect(own?.kind == .transfer)
        #expect(own?.transferPairID == nil)
        // Перевод человеку (P2P) без пары остаётся расходом.
        #expect(plan.newTransactions[2].kind == .expense)
    }

    @Test("Остаток по проведению требует полного периода, при пересечении ждём согласия даже до выбора пары",
          arguments: ["valid", "missing", "pending", "outside", "noPeriod", "warning", "otherBank", "ordinary"])
    func postingBalance(_ variant: String) {
        let usePosting = variant != "ordinary"
        let parserBank = BankInfo(id: bank.id, name: bank.name, country: "BY",
                                  hasOverlappingFormats: true, usesPostingDatesForBalance: usePosting)
        let account = Account(name: "Карта", kind: .card, currency: .byn,
                              bankID: variant == "otherBank" ? "by.other" : bank.id)
        let period = DateInterval(start: start, duration: 86_399)
        var first = row(-500, "Магазин", hours: -48)
        first.postedAt = period.start
        var second = row(-200, "Аптека")
        second.postedAt = variant == "outside" ? period.end.addingTimeInterval(1) : period.end
        if variant == "missing" { second.postedAt = nil }
        if variant == "pending" { second.isPending = true }
        let statement = ParsedStatement(
            accountHint: AccountHint(currency: .byn), period: variant == "noPeriod" ? nil : period,
            openingBalance: Money(minorUnits: 1_000, currency: .byn),
            closingBalance: Money(minorUnits: 300, currency: .byn), rows: [first, second],
            warnings: variant == "warning" ? [ParseWarning(reason: .unreadableAmount)] : []
        )
        let plan = ImportPlanner.plan(
            statement: statement, bank: parserBank, account: account, isNewAccount: false,
            existingFingerprints: [], existingAccounts: [account], earliestTransactionDate: period.end,
            recentTransactions: [], walletName: "Наличные"
        )
        #expect(plan.newTransactions.count == 2)
        #expect(plan.proposedOpeningBalance?.minorUnits == (variant == "valid" ? 1_000 : nil))
        #expect(plan.updatesOpeningBalance == !usePosting)
        #expect(plan.account.openingBalance.minorUnits == (usePosting ? 0 : 1_000))
    }

    @Test("Пояснение об овердрафте допускает предложение только при полной сверке остатков",
          arguments: ["complete", "missingOpening", "missingClosing", "mismatch", "skipped"])
    func overdraftOverlap(_ variant: String) {
        let parserBank = BankInfo(id: bank.id, name: bank.name, country: "BY",
                                  hasOverlappingFormats: true, usesPostingDatesForBalance: true)
        let account = Account(name: "Карта", kind: .card, currency: .byn, bankID: bank.id)
        var payment = row(-500, "Магазин")
        payment.postedAt = start
        var statement = ParsedStatement(
            accountHint: AccountHint(currency: .byn), period: DateInterval(start: start, duration: 86_399),
            openingBalance: Money(minorUnits: 1_000, currency: .byn),
            closingBalance: Money(minorUnits: 500, currency: .byn), rows: [payment],
            warnings: [ParseWarning(reason: .settledOverdraft(count: 2))]
        )
        switch variant {
        case "missingOpening": statement.openingBalance = nil
        case "missingClosing": statement.closingBalance = nil
        case "mismatch": statement.closingBalance = Money(minorUnits: 501, currency: .byn)
        case "skipped":
            // Даже при совпадении остатков отметка для холдов не доказывает полноту проводок.
            statement.warnings.append(ParseWarning(reason: .unreadableRow("Строка"), isInformational: true))
        default: break
        }
        let plan = ImportPlanner.plan(
            statement: statement, bank: parserBank, account: account, isNewAccount: false,
            existingFingerprints: [], existingAccounts: [account], earliestTransactionDate: start,
            recentTransactions: [], walletName: "Наличные"
        )
        #expect(plan.proposedOpeningBalance?.minorUnits == (variant == "complete" ? 1_000 : nil))
        #expect(!plan.updatesOpeningBalance && plan.accountsToSave.isEmpty)
    }

    @Test("Более ранняя выписка в существующий счёт задаёт его начальный остаток")
    func earlierStatementUpdatesOpeningBalance() {
        var statement = statement
        statement.period = DateInterval(start: start, duration: 86_400)
        statement.openingBalance = Money(minorUnits: 100_000, currency: .byn)
        let account = Account(
            name: "Карта", kind: .card, currency: .byn, bankID: "by.test", maskedNumber: "•• 4321",
            openingBalance: Money(minorUnits: 5_000, currency: .byn)
        )
        func plan(earliest: Date?) -> ImportPlan {
            ImportPlanner.plan(
                statement: statement, bank: bank, account: account, isNewAccount: false,
                existingFingerprints: [], existingAccounts: [account], earliestTransactionDate: earliest,
                recentTransactions: [], walletName: "Наличные"
            )
        }

        // Операции счёта начинаются позже выписки (или их нет): остаток берётся из выписки.
        for earliest in [start.addingTimeInterval(30 * 86_400), nil] {
            let later = plan(earliest: earliest)
            #expect(later.updatesOpeningBalance)
            #expect(later.account.openingBalance.minorUnits == 100_000)
            #expect(later.accountsToSave.contains { $0.id == account.id })
            #expect(later.previousOpeningBalance?.minorUnits == 5_000)
        }

        // Операции начинаются через месяц после конца выписки: возможно, пропущен период.
        #expect(plan(earliest: start.addingTimeInterval(30 * 86_400)).mayMissPeriod)
        #expect(!plan(earliest: start.addingTimeInterval(3 * 86_400)).mayMissPeriod)
        #expect(!plan(earliest: nil).mayMissPeriod)

        // Только конечный остаток: начальный восстанавливается, как у нового счёта.
        statement.openingBalance = nil
        statement.closingBalance = Money(minorUnits: 38_450, currency: .byn)
        #expect(plan(earliest: nil).account.openingBalance.minorUnits == 100_000)
        statement.openingBalance = Money(minorUnits: 100_000, currency: .byn)
        statement.closingBalance = nil

        // Есть операция раньше начала выписки: остаток не трогается.
        let earlier = plan(earliest: start.addingTimeInterval(-86_400))
        #expect(!earlier.updatesOpeningBalance)
        #expect(earlier.account.openingBalance.minorUnits == 5_000)
        #expect(!earlier.accountsToSave.contains { $0.id == account.id })
        #expect(earlier.previousOpeningBalance == nil)
    }

    @Test("Для исправления нужны обе суммы, полный период и действующий точный повтор на выбранном счёте",
          arguments: ["opening", "closing", "period", "earlier", "warning", "mismatch", "currency", "zero",
                      "deleted", "missing", "pending", "hold", "transfer", "original", "date", "other", "file", "alternative"])
    func rejectsUnverifiedCorrection(_ reason: String) {
        let account = Account(name: "Карта", kind: .card, currency: .byn, bankID: bank.id, maskedNumber: "4321")
        var input = ParsedStatement(
            accountHint: AccountHint(maskedNumber: "4321", currency: .byn), period: DateInterval(start: start, duration: 1),
            openingBalance: Money(minorUnits: 1_000, currency: .byn), closingBalance: Money(minorUnits: 900, currency: .byn),
            rows: [row(-100, "Платёж")]
        )
        // Номер банка сам по себе не подтверждает сумму, валюту и дату операции.
        input.rows[0].bankReference = "R1"
        var earliest = start
        switch reason {
        case "opening": input.openingBalance = nil
        case "closing": input.closingBalance = nil
        case "period": input.period = nil
        case "earlier": earliest = start.addingTimeInterval(-1)
        case "warning": input.warnings = [ParseWarning(reason: .unreadableAmount)]
        case "mismatch": input.closingBalance?.minorUnits += 1
        case "currency": input.rows[0].amount.currency = .usd
        case "zero":
            input.rows[0].amount = .zero(.byn)
            input.closingBalance = input.openingBalance
        case "hold": input.rows[0].isPending = true
        default: break
        }
        let fingerprint = ImportDeduplicator.fingerprints(for: input.rows, accountID: account.id)[0]
        var saved = FinanceTransaction(
            accountID: account.id, bookedAt: start, amount: input.rows[0].amount, merchantRaw: "Платёж",
            source: .imported, importBatchID: UUID(), fingerprint: fingerprint
        )
        var confirmed: [String: ImportFingerprints.Confirmation] = [:]
        switch reason {
        case "deleted": saved.deletedAt = start
        case "pending": saved.isPending = true
        case "transfer":
            saved.kind = .transfer
            saved.amount.minorUnits -= 1
        case "original":
            saved.kind = .transfer
            saved.originalAmount = Money(minorUnits: -50, currency: .usd)
        case "date": saved.bookedAt = start.addingTimeInterval(1)
        case "other": saved.accountID = Account.ID()
        case "alternative":
            saved.fingerprint = "ref:другое"
            confirmed[fingerprint] = .init(transactionID: saved.id, originalFingerprint: saved.fingerprint, batchID: UUID())
        default: break
        }
        let prior = BankInfo(id: bank.id, name: bank.name, country: bank.country, hasOverlappingFormats: true)
        let other = ImportBatch(id: UUID(), accountID: Account.ID(), bankName: bank.name, fileName: "Повтор.csv",
                                fileHash: "file", transactionCount: 1)
        let plan = ImportPlanner.plan(
            statement: input, bank: prior, account: account, isNewAccount: false,
            existingFingerprints: saved.fingerprint.map { [$0] } ?? [], confirmedPostings: confirmed,
            existingAccounts: [account], earliestTransactionDate: earliest, recentTransactions: [],
            accountTransactions: reason == "missing" ? [] : [saved],
            previousFileBatches: reason == "file" ? [other] : [], walletName: "Наличные"
        )
        #expect(plan.newTransactions.isEmpty && plan.duplicates == 1)
        #expect(plan.proposedOpeningBalance == nil && !plan.updatesOpeningBalance)
        #expect(!plan.hasChanges && plan.accountsToSave.isEmpty && plan.previousOpeningBalance == nil)
    }

    @Test("Одинаковый номер операции у двух строк даёт разные отпечатки")
    func repeatedReference() {
        let rows = [
            ParsedRow(bookedAt: start, amount: Money(minorUnits: -1_000, currency: .byn), description: "Покупка", bankReference: "R1"),
            ParsedRow(bookedAt: start, amount: Money(minorUnits: -20, currency: .byn), description: "Комиссия", bankReference: "R1"),
        ]
        #expect(ImportDeduplicator.fingerprints(for: rows, accountID: Account.ID()) == ["ref:R1", "ref:R1#1"])
    }

    @Test("Удалённый кошелёк из базы не воскрешается при импорте")
    func deletedWalletIDs() {
        let account = ImportPlanner.proposedAccount(for: statement, bank: bank)
        let stable = CashWithdrawals.wallet(for: .byn, among: [], name: "Наличные").id
        let plan = ImportPlanner.plan(
            statement: statement, bank: bank, account: account, isNewAccount: true,
            existingFingerprints: [], existingAccounts: [], earliestTransactionDate: nil, deletedAccountIDs: [stable],
            recentTransactions: [], walletName: "Наличные", excludedLinks: []
        )
        #expect(plan.newWallets.count == 1)
        #expect(plan.newWallets.first?.id != stable)
    }

    @Test("Снятые в превью связи не применяются, а идентификаторы плана стабильны")
    func excludedLinks() {
        let account = ImportPlanner.proposedAccount(for: statement, bank: bank)
        let income = FinanceTransaction(
            accountID: Account.ID(), bookedAt: start.addingTimeInterval(2 * 3_600),
            amount: Money(minorUnits: 50_000, currency: .byn), merchantRaw: "CH Payment BLR MINSK P2P SDBO", source: .imported
        )
        let first = plan(account: account, saved: [income])
        let second = plan(account: account, saved: [income], excluded: first.links)

        #expect(second.links.map(\.id) == first.links.map(\.id))
        #expect(second.links.allSatisfy { $0.isExcluded })
        #expect(second.newTransactions.map(\.id) == first.newTransactions.map(\.id))
        #expect(second.newTransactions.allSatisfy { $0.kind == .expense && $0.transferPairID == nil })
        #expect(second.walletTransactions.isEmpty && second.newWallets.isEmpty && second.updatedTransactions.isEmpty)
    }

    @Test("Зачёт повтора временно скрывает снятую связь и не освобождает вторую сторону",
          arguments: [false, true], [false, true])
    func transferExclusionPosting(incoming: Bool, bothNew: Bool) throws {
        let target = Account(name: "Карта", kind: .card, currency: .byn)
        let other = Account(name: "Другой банк", kind: .card, currency: .byn)
        let bank = BankInfo(id: self.bank.id, name: self.bank.name, country: self.bank.country, hasOverlappingFormats: true)
        let amount: Int64 = incoming ? 10_000 : -10_000
        var rows = [row(amount, "Перевод 123456"), row(bothNew ? -amount : amount, "Перевод 123456", hours: 0.25)]
        for index in rows.indices { rows[index].postedAt = rows[index].bookedAt }
        let partner = FinanceTransaction(
            accountID: other.id, bookedAt: start.addingTimeInterval(bothNew ? 3_600 : 0),
            amount: rows[1].amount.negated, merchantRaw: "Перевод P2P", source: .manual
        )
        let batch = UUID()
        func preview(_ excluded: [ImportLink], skipping ids: Set<FinanceTransaction.ID> = []) -> ImportPlan {
            ImportPlanner.plan(
                statement: ParsedStatement(accountHint: AccountHint(currency: .byn), rows: rows),
                bank: bank, account: target, isNewAccount: false, existingFingerprints: [],
                existingAccounts: [target, other], earliestTransactionDate: nil, recentTransactions: [partner],
                walletName: "Наличные", excludedLinks: excluded, excludedPostingIDs: ids, batchID: batch
            )
        }
        let initial = preview([])
        let link = try #require(initial.links.first)
        let first = try #require(initial.newTransactions.first)
        try #require(first.transferPairID == link.id)
        let skipped = preview([link], skipping: [first.id])
        #expect(skipped.newTransactions.count == 1 && skipped.links.isEmpty)
        #expect(skipped.transferLinks.isEmpty && skipped.newTransactions.first?.transferPairID == nil)
        let restored = preview([link])
        #expect(restored.links.map(\.id) == [link.id] && restored.links.first?.isExcluded == true)
        #expect(restored.newTransactions.allSatisfy { $0.transferPairID == nil })
    }

    @Test("План не предлагает замену, если новая сторона снятой пары уже записана другой партией",
          arguments: [false, true])
    func transferDecisionBatchRole(incoming: Bool) throws {
        let target = Account(name: "Карта", kind: .card, currency: .byn)
        let amount: Int64 = incoming ? 10_000 : -10_000
        let statement = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: [
            row(amount, "Перевод 123456"), row(-amount, "Перевод 123456"), row(amount, "Перевод 123456", hours: 1)
        ])
        let batch = UUID()
        func preview(_ excluded: [ImportLink], saved: [FinanceTransaction]) -> ImportPlan {
            ImportPlanner.plan(
                statement: statement, bank: bank, account: target, isNewAccount: false,
                existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [target],
                earliestTransactionDate: saved.first?.bookedAt, recentTransactions: saved,
                walletName: "Наличные", excludedLinks: excluded, batchID: batch
            )
        }
        let initial = preview([], saved: [])
        let link = try #require(initial.links.first)
        var occupied = incoming ? link.outgoing : link.incoming
        occupied.importBatchID = UUID()
        let rebuilt = preview([link], saved: [occupied])
        #expect(rebuilt.links.isEmpty && rebuilt.transferLinks.isEmpty)
        #expect(rebuilt.newTransactions.count == 2 && rebuilt.newTransactions.allSatisfy { $0.transferPairID == nil })
    }

    @Test("Свой кошелёк наличных используется, новый не создаётся")
    func reusesWallet() {
        let account = ImportPlanner.proposedAccount(for: statement, bank: bank)
        let wallet = Account(name: "Кошелёк", kind: .cash, currency: .byn)
        let plan = plan(account: account, existingAccounts: [wallet])
        #expect(plan.newWallets.isEmpty)
        #expect(plan.walletTransactions.first?.accountID == wallet.id)
    }

    @Test("Отказ на холде блокирует автоматические переводы, включая наличные и встречную операцию",
          arguments: ["ATM BLR MINSK ATM 1", "Перевод между своими счетами", "P2P"])
    func postedHoldDeclined(_ description: String) throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let other = Account(name: "Вторая", kind: .card, currency: .byn)
        let payment = row(-700, description)
        var pending = payment
        pending.isPending = true
        let key = ImportDeduplicator.fingerprint(for: pending, accountID: card.id, occurrence: 0)
        let hold = FinanceTransaction(
            accountID: card.id, bookedAt: start, amount: payment.amount, merchantRaw: description,
            transferDeclined: true, source: .imported, fingerprint: key, isPending: true
        )
        let incoming = FinanceTransaction(
            accountID: other.id, bookedAt: start, amount: payment.amount.negated,
            merchantRaw: "P2P", source: .imported
        )
        let plan = ImportPlanner.plan(
            statement: ParsedStatement(accountHint: AccountHint(currency: .byn), rows: [payment]),
            bank: bank, account: card, isNewAccount: false,
            existingFingerprints: [key], existingAccounts: [card, other], earliestTransactionDate: start,
            recentTransactions: [hold, incoming], accountTransactions: [hold], walletName: "Наличные"
        )
        let replacement = try #require(plan.newTransactions.first)
        #expect(plan.supersededHolds == [hold.id])
        #expect(replacement.kind == .expense && replacement.transferDeclined && replacement.transferPairID == nil)
        #expect(plan.walletTransactions.isEmpty && plan.updatedTransactions.isEmpty && plan.links.isEmpty)
    }

    @Test("Холд: свой отпечаток, без наличных; проведённая строка заменяет сохранённый холд с его категорией")
    func holds() throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "by.test")
        let atm = ParsedRow(
            bookedAt: start, amount: Money(minorUnits: -10_000, currency: .byn),
            description: "ATM BLR MINSK ATM 1", isPending: true
        )
        var posted = atm
        posted.isPending = false
        #expect(ImportDeduplicator.fingerprint(for: atm, accountID: card.id, occurrence: 0)
            == "p" + ImportDeduplicator.fingerprint(for: posted, accountID: card.id, occurrence: 0))

        func plan(_ rows: [ParsedRow], saved: [FinanceTransaction] = [], warnings: [ParseWarning] = []) -> ImportPlan {
            ImportPlanner.plan(
                statement: ParsedStatement(accountHint: AccountHint(currency: .byn), rows: rows, warnings: warnings),
                bank: bank, account: card, isNewAccount: false,
                existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [card],
                earliestTransactionDate: saved.map(\.bookedAt).min(),
                recentTransactions: saved, accountTransactions: saved, walletName: "Наличные"
            )
        }

        // Снятие в обработке остаётся расходом счёта: кошелёк получит сторону после проведения.
        let first = plan([atm])
        #expect(first.newTransactions.map(\.isPending) == [true])
        #expect(first.newTransactions.first?.kind == .expense)
        #expect(first.walletTransactions.isEmpty && first.links.isEmpty)
        #expect(first.newHoldCount == 1)

        var hold = first.newTransactions[0]
        let groceries = FinanceCategory.ID()
        hold.categoryID = groceries
        hold.categoryLocked = true
        hold.note = "в долг"
        // При пропуске другой строки не подтверждаем замену и не списываем сумму дважды.
        let warning = ParseWarning(line: 2, reason: .invalidDate(number: 1, value: "30.02.2026"))
        let partial = plan([posted], saved: [hold], warnings: [warning])
        #expect(partial.supersededHolds.isEmpty && partial.newTransactions.isEmpty)
        #expect(partial.snapshot.supersededHolds.isEmpty)
        #expect(partial.walletTransactions.isEmpty && partial.duplicates == 0)
        #expect(partial.statement.warnings.last?.reason == .deferredHolds(count: 1))
        // В исправленной выписке операция доступна для обычного сопоставления.
        let second = plan([posted], saved: [hold])
        #expect(second.replacedHolds.map(\.id) == [hold.id])
        #expect(second.supersededHolds == [hold.id])
        let replacement = try #require(second.newTransactions.first)
        #expect(!replacement.isPending)
        // Категорию выбрал пользователь: она переходит, и наличными операция не становится.
        #expect(replacement.categoryID == groceries && replacement.categoryLocked)
        #expect(replacement.note == "в долг")
        #expect(second.walletTransactions.isEmpty)

        // Повтор первой выписки, когда операция уже проведена: холд не возвращается.
        var savedPosted = second.newTransactions[0]
        savedPosted.fingerprint = ImportDeduplicator.fingerprint(for: posted, accountID: card.id, occurrence: 0)
        let repeated = plan([atm], saved: [savedPosted])
        #expect(repeated.newTransactions.isEmpty && repeated.duplicates == 1)
        let incomplete = plan([atm], saved: [savedPosted], warnings: [warning])
        #expect(incomplete.newTransactions.isEmpty && incomplete.duplicates == 1)
    }
}
