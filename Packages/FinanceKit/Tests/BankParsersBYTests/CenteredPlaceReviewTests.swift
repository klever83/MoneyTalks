import BankParsersBY
import Domain
import Foundation
import Persistence
@testable import StatementImport
import Testing

extension CenteredPlaceTests {
    /// Отдельный фрагмент у верхнего поля стоит далеко от новой даты.
    private func continuation(_ fragment: String, next: [String]) throws -> ParsedStatement {
        var rows = Self.rows
        rows[1].place = next
        var pdf = Self.pdf(split: true, rows: rows)
        for i in pdf.pages[1].indices where pdf.pages[1][i].y >= 92 { pdf.pages[1][i].y += 36 }
        pdf.text(fragment, x: 300, y: 92)
        return try Fixture.parse(pdf)
    }

    @Test("Отдельное продолжение перед однострочным местом не теряет 12 BYN")
    func reviewContinuation() throws {
        let split = try continuation("DEPT", next: ["ORBIT"])
        var rows = Self.rows
        rows[0].place[2] += " DEPT"
        rows[1].place = ["ORBIT"]
        let joined = try Fixture.parse(Self.pdf(split: false, rows: rows))
        #expect(split.rows.map(\.pageDetail) == ["LUNA CITY-NORTH SECTOR-R DEPT", "ORBIT"])
        #expect(split.warnings.isEmpty)
        for (old, next) in [(split, joined), (joined, split)] {
            let again = plan(next, plan(old).newTransactions)
            #expect(again.duplicates == 2)
            #expect(again.newTransactions.isEmpty)
        }
    }

    @Test("Старое продолжение слева и усечённое место справа защищены в обоих порядках")
    func reviewBothSides() throws {
        var rows = Self.rows
        rows[0].place[2] += " LUNA"
        rows[1].place.removeFirst()
        let old = try Fixture.parse(Self.pdf(split: false, rows: rows))
        var shifted = Self.pdf(split: true)
        for i in shifted.pages[1].indices where shifted.pages[1][i].y > 92 { shifted.pages[1][i].y += 36 }
        let distant = try Fixture.parse(shifted)
        #expect(distant.rows.map(\.description) == old.rows.map(\.description))
        #expect(distant.warnings.isEmpty)
        for split in [true, false] {
            let centered = try Fixture.parse(Self.pdf(split: split))
            for (first, next) in [(distant, centered), (old, centered), (centered, distant), (centered, old)] {
                let saved = plan(first).newTransactions
                let replay = plan(next, saved)
                #expect(replay.newTransactions.isEmpty)
                let balance = (saved + replay.newTransactions).reduce(Int64(10_000)) { $0 + $1.amount.minorUnits }
                #expect(balance == 7_100)
                if replay.duplicates != 2 {
                    #expect(replay.statement.warnings.map(\.reason) == [.deferredTransactions(count: 2)])
                }
            }
        }
    }

    @Test("Переход между двумя прежними вариантами левой строки требует сверки только одной покупки")
    func leftSideOnly() throws {
        var rows = Self.rows
        rows[0].place[2] += " LUNA"
        rows[1].place.removeFirst()
        let withTail = try Fixture.parse(Self.pdf(split: false, rows: rows))
        let withoutTail = try legacy()
        for (old, next) in [(withTail, withoutTail), (withoutTail, withTail)] {
            let again = plan(next, plan(old).newTransactions)
            #expect(again.duplicates == 1)
            #expect(again.newTransactions.isEmpty)
            #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        }
    }

    @Test("После отсрочки новый платёж получает первый свободный номер при любой разбивке")
    func reviewNumbering() throws {
        let saved = plan(try legacy()).newTransactions
        for code in ["5411", "5912"] {
            var extra = Self.rows[1]
            extra.place = ["LUNA CITY-NORTH", "SECTOR-R"]
            extra.mcc = code
            extra.balance = "54.00"
            let file = try Fixture.parse(Self.pdf(split: false, rows: Self.rows + [extra], closing: extra.balance))
            var reversed = file
            reversed.rows.swapAt(1, 2)
            extra.balance = "83.00"
            let single = try Fixture.parse(Self.pdf(split: false, rows: [extra], closing: extra.balance))
            let firstKey = plan(single).newTransactions.first?.fingerprint
            for first in [file, reversed] {
                let next = plan(first, saved)
                #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
                #expect(next.newTransactions.map(\.mcc) == [Int(code)])
                #expect(next.newTransactions.first?.fingerprint == firstKey)
                let after = saved + next.newTransactions
                for other in [first, file, reversed, single] {
                    let again = plan(other, after)
                    #expect(again.newTransactions.isEmpty)
                    let balance = (after + again.newTransactions).reduce(Int64(10_000)) { $0 + $1.amount.minorUnits }
                    #expect(balance == 5_400)
                    let warnings: [ParseWarning.Reason] = other.rows.count == 1 ? [] : [.deferredTransactions(count: 1)]
                    #expect(again.statement.warnings.map(\.reason) == warnings)
                }
            }
        }
    }

    @Test("Совпадение полного ключа при разных MCC или исходных суммах не прячет покупку")
    func reviewDirectConflict() throws {
        for currency in [false, true] {
            var rows = Self.rows
            if currency {
                for i in rows.indices { rows[i].currency = "USD" }
                rows[1].amount = "5.00"
            } else {
                rows[1].mcc = "5912"
            }
            let old = try Fixture.parse(Self.pdf(split: false, rows: rows))
            rows[1].amount = currency ? "6.00" : "17.00"
            rows[1].mcc = "5411"
            let current = try Fixture.parse(Self.pdf(split: true, rows: rows))
            for (first, next) in [(old, current), (current, old)] {
                let saved = plan(first).newTransactions
                let fresh = plan(next, saved)
                #expect(fresh.duplicates == 1)
                #expect(fresh.newTransactions.map(\.amount.minorUnits) == [-1_700])
                let after = saved + fresh.newTransactions
                #expect(Set(after.compactMap(\.fingerprint)).count == 3)
                for file in [first, next] {
                    let again = plan(file, after)
                    #expect(again.duplicates == 2)
                    #expect(again.newTransactions.isEmpty)
                }
            }
        }
    }

    @Test("После отката нулевого номера оставшийся короткий ключ защищает обе вёрстки")
    func reviewRollbackGap() async throws {
        let store = StatementWrapTests()
        let database = try AppDatabase.inMemory()
        let bank = BankParsersBY.belarusbank
        let accounts = GRDBAccountRepository(database: database)
        let transactions = GRDBTransactionRepository(database: database)
        try await accounts.save(card)
        func save(_ file: ParsedStatement) async throws -> ImportPlan {
            let (preview, _) = try await store.storedReplay(file, in: database, bank: bank)
            try await store.saveImport(preview, in: database)
            return preview
        }
        var short = Self.rows[1]
        short.place.removeFirst()
        var other = short
        other.mcc = "5912"
        other.balance = "83.00"
        let first = try await save(Fixture.parse(Self.pdf(split: false, rows: [other], closing: other.balance)))
        other.balance = "71.00"
        short.balance = "54.00"
        let rows = [Self.rows[0], other, short]
        let second = try await save(Fixture.parse(Self.pdf(split: false, rows: rows, closing: "54.00")))
        #expect(second.newTransactions.count == 2)
        try await GRDBImportRepository(database: database).rollback(first.batchID)
        let keys = try await transactions.fingerprints(accountID: card.id)
        #expect(keys == Set(second.newTransactions.compactMap(\.fingerprint)))
        var balances = accounts.observeBalances().makeAsyncIterator()
        let balance = try await balances.next()?[card.id]?.minorUnits
        #expect(balance == 7_100)
        for split in [false, true] {
            let current = try Fixture.parse(Self.pdf(split: split))
            let (again, _) = try await store.storedReplay(current, in: database, bank: bank)
            #expect(again.duplicates == 1)
            #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
            #expect(again.newTransactions.isEmpty)
        }
        let (direct, _) = try await store.storedReplay(legacy(), in: database, bank: bank)
        #expect(direct.duplicates == 2)
        #expect(direct.newTransactions.isEmpty)
    }

    @Test("Несколько пропущенных номеров не скрывают оставшуюся запись без сведений о партии")
    func sparseHistory() throws {
        var old = try legacy()
        let short = try #require(old.rows.last)
        old.rows += Array(repeating: short, count: 4)
        old.closingBalance = Money(minorUnits: 300, currency: .byn)
        let all = plan(old).newTransactions
        try #require(all.count == 6)
        var last = try #require(all.last)
        last.importBatchID = nil
        let remaining = [all[0], last]
        for split in [true, false] {
            let file = try Fixture.parse(Self.pdf(split: split))
            let next = plan(file, remaining)
            #expect(next.duplicates == 1)
            #expect(next.newTransactions.isEmpty)
            #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        }
    }

    @Test("Неизвестный MCC не позволяет выбрать одного из двух продавцов по номеру")
    func missingCode() throws {
        var old = try legacy()
        old.rows[1].mcc = nil
        let saved = plan(old).newTransactions
        var extra = Self.rows[1]
        extra.mcc = "5912"
        extra.balance = "54.00"
        var file = try Fixture.parse(Self.pdf(split: false, rows: Self.rows + [extra], closing: extra.balance))
        for _ in 0..<2 {
            let next = plan(file, saved)
            #expect(next.duplicates == 1)
            #expect(next.newTransactions.isEmpty)
            #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 2)])
            file.rows.reverse()
        }
    }

    @Test("Один короткий ключ откладывает ровно один из одинаковых платежей")
    func reviewMultiplicity() throws {
        var history = plan(try legacy()).newTransactions
        var rows = Self.rows
        for i in 1...3 {
            var extra = Self.rows[1]
            extra.balance = "\(71 - i * 17).00"
            rows.append(extra)
            for split in [i.isMultiple(of: 2), !i.isMultiple(of: 2)] {
                let file = try Fixture.parse(Self.pdf(split: split, rows: rows, closing: extra.balance))
                let next = plan(file, history)
                #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
                let count = split == i.isMultiple(of: 2) ? 1 : 0
                #expect(next.newTransactions.count == count)
                history += next.newTransactions
                #expect(history.count == rows.count)
                let again = plan(file, history)
                #expect(again.duplicates == rows.count - 1)
                #expect(again.newTransactions.isEmpty)
                #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
            }
        }
    }

    @Test("Две встречные гипотезы не исключают третью покупку с независимым MCC")
    func reviewIndependent() throws {
        var extra = Self.rows[1]
        extra.place.removeFirst()
        extra.mcc = "5912"
        extra.balance = "54.00"
        let old = try Fixture.parse(Self.pdf(split: false, rows: Self.rows + [extra], closing: extra.balance))
        let saved = plan(old).newTransactions
        extra.place = Self.place
        extra.mcc = "5999"
        var pdf = Self.pdf(split: true, rows: Self.rows + [extra], closing: extra.balance)
        pdf.pages[1].removeAll { $0.x == 300 && $0.y == 92 }
        let file = try Fixture.parse(pdf)
        let next = plan(file, saved)
        #expect(next.newTransactions.map(\.mcc) == [5999])
        #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        let again = plan(file, saved + next.newTransactions)
        #expect(again.duplicates == 2)
        #expect(again.newTransactions.isEmpty)
        #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
    }

    @Test("Последовательные печатные номера не входят в ячейку места")
    func reviewFooter() throws {
        for (a, b) in [("1/2", "2/2"), ("Стр. 1", "Стр. 2")] {
            var pdf = Self.pdf(split: true)
            pdf.pages[0].append(.init(text: a, x: 24, y: 826))
            pdf.text(b, x: 24, y: 826)
            let file = try Fixture.parse(pdf)
            let joined = try Fixture.parse(Self.pdf(split: false))
            #expect(file.rows.map(\.description) == joined.rows.map(\.description))
            #expect(file.warnings.isEmpty)
            let again = plan(joined, plan(file).newTransactions)
            #expect(again.duplicates == 2)
            #expect(again.statement.warnings.isEmpty)
        }
    }

    @Test("Пропуск листа сохраняет предупреждение вместе с отсрочкой другой покупки")
    func bothWarnings() throws {
        var extra = Self.rows[1]
        extra.performed.time = "10:15"
        extra.balance = "54.00"
        var rows = Self.rows + [extra]
        var pdf = Self.pdf(split: true, rows: rows, closing: "54.00")
        pdf.pages[0].append(.init(text: "1/3", x: 24, y: 826))
        pdf.text("3/3", x: 24, y: 826)
        let current = try Fixture.parse(pdf)
        rows[1].place.removeFirst()
        rows[2].place.removeFirst()
        let old = try Fixture.parse(Self.pdf(split: false, rows: rows, closing: "54.00"))
        let next = plan(current, plan(old).newTransactions)
        let warnings: [ParseWarning.Reason] = [.unassignedFragment(page: 2), .deferredTransactions(count: 1)]
        #expect(next.statement.warnings.map(\.reason) == warnings)
        #expect(next.duplicates == 2)
        #expect(next.newTransactions.isEmpty)
    }

    @Test("Старое продолжение слева подтверждает границу слова при склейке обеих ячеек")
    func fusedBothSides() throws {
        var rows = Self.rows
        rows[0].place[2] += " LUNA"
        rows[1].place.removeFirst()
        let old = try Fixture.parse(Self.pdf(split: false, rows: rows))
        for i in rows.indices { rows[i].place = ["LUNACITY-NORTH", "SECTOR-R"] }
        let current = try Fixture.parse(Self.pdf(split: false, rows: rows))
        var repeated = old
        repeated.rows.insert(old.rows[0], at: 0)
        repeated.closingBalance = Money(minorUnits: 5_900, currency: .byn)
        let sparse = Array(plan(repeated).newTransactions.dropFirst())
        for history in [plan(old).newTransactions, sparse] {
            let next = plan(current, history)
            #expect(next.newTransactions.isEmpty)
            #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 2)])
        }
    }

    @Test("Перенос нескольких слов между строками сохраняет защиту старого короткого имени")
    func reviewWords() throws {
        var rows = Self.rows
        for i in rows.indices { rows[i].place[0] = "BLUE LUNA" }
        let saved = plan(try legacy(rows: rows)).newTransactions
        for place in [["BLUE", "LUNA CITY-NORTH", "SECTOR-R"], ["BLUE LUNA CITY-NORTH", "SECTOR-R"]] {
            rows[1].place = place
            let current = try Fixture.parse(Self.pdf(split: false, rows: rows))
            let again = plan(current, saved)
            #expect(again.duplicates == 1)
            #expect(again.newTransactions.isEmpty)
            #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        }
    }
}

extension CenteredPlaceTests {
    @Test("Сверка в обе стороны опирается на границы слов и в соседней полной ячейке")
    func reprintedFirstLine() throws {
        var rows = Self.rows
        for i in rows.indices { rows[i].place[0] = "BLUE LUNA" }
        let full = try Fixture.parse(Self.pdf(split: true, rows: rows))
        rows[1].place = ["BLUE", "LUNA CITY-NORTH", "SECTOR-R"]
        var lost = Self.pdf(split: true, rows: rows)
        lost.pages[1].removeAll { $0.x == 300 && $0.y == 92 }
        let partial = try Fixture.parse(lost)
        #expect(partial.rows.last?.pageDetail == "LUNA CITY-NORTH SECTOR-R")
        let short = try legacy()
        rows = Self.rows
        rows[1].place = ["LUNACITY-NORTH", "SECTOR-R"]
        let fused = try Fixture.parse(Self.pdf(split: false, rows: rows))
        #expect(fused.rows.last?.pageDetail == "LUNACITY-NORTH SECTOR-R")
        rows[0].place = rows[1].place
        let bothFused = try Fixture.parse(Self.pdf(split: false, rows: rows))
        for (old, next) in [(full, partial), (partial, full), (short, fused), (short, bothFused)] {
            let again = plan(next, plan(old).newTransactions)
            #expect(again.duplicates == 1)
            #expect(again.newTransactions.isEmpty)
            #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        }
    }

    @Test("Совпадение внутри слова или на границе с видом операции не сокращает место")
    func intactWords() throws {
        let current = try Fixture.parse(Self.pdf(split: false))
        for place in [["NORTH", "SECTOR-R"], ["UNA CITY-NORTH", "SECTOR-R"], ["SECTOR-R"]] {
            var rows = Self.rows
            rows[1].place = place
            let old = try Fixture.parse(Self.pdf(split: false, rows: rows))
            let again = plan(current, plan(old).newTransactions)
            #expect(again.newTransactions.map(\.amount.minorUnits) == [-1_700])
            #expect(again.statement.warnings.isEmpty)
        }
    }

    @Test("Общее короткое место не позволяет выбрать магазин, независимый MCC остаётся")
    func competingShops() throws {
        let saved = plan(try legacy()).newTransactions
        var other = Self.rows[1]
        other.place[0] = "NOVA"
        other.balance = "54.00"
        var independent = other
        independent.mcc = "5999"
        independent.balance = "37.00"
        let rows = Self.rows + [other, independent]
        let current = try Fixture.parse(Self.pdf(split: false, rows: rows, closing: "37.00"))
        var reverse = current
        reverse.rows.reverse()
        let next = plan(current, saved)
        #expect(next.duplicates == 1)
        #expect(next.newTransactions.map(\.mcc) == [5999])
        #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 2)])
        for file in [current, reverse] {
            let after = plan(file, saved + next.newTransactions)
            #expect(after.newTransactions.isEmpty)
            #expect(after.duplicates == 2)
            #expect(after.statement.warnings.map(\.reason) == [.deferredTransactions(count: 2)])
        }
    }

    @Test("Запись после отсрочки, перестановка покупок и откат не оставляют лишний номер",
          arguments: ["5411", "5912"])
    func storedNumbers(_ code: String) async throws {
        let database = try AppDatabase.inMemory()
        let store = StatementWrapTests()
        let bank = BankParsersBY.belarusbank
        let first = try store.firstImport(legacy(), bank: bank)
        try await store.saveImport(first, in: database)
        var extra = Self.rows[1]
        extra.place = ["LUNA CITY-NORTH", "SECTOR-R"]
        extra.mcc = code
        extra.balance = "54.00"
        let rows = Self.rows + [extra]
        let file = try Fixture.parse(Self.pdf(split: false, rows: rows, closing: "54.00"))
        let (next, _) = try await store.storedReplay(file, in: database, bank: bank)
        try #require(next.newTransactions.count == 1)
        #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        try await store.saveImport(next, in: database)
        var reverse = try Fixture.parse(Self.pdf(split: true, rows: rows, closing: "54.00"))
        reverse.rows.reverse()
        for replay in [file, reverse] {
            let (after, history) = try await store.storedReplay(replay, in: database, bank: bank)
            #expect(after.newTransactions.isEmpty)
            #expect(after.duplicates == 2)
            #expect(after.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
            #expect(store.balance(after: after, history: history) == 5_400)
        }
        try await GRDBImportRepository(database: database).rollback(next.batchID)
        let (restored, history) = try await store.storedReplay(reverse, in: database, bank: bank)
        #expect(restored.newTransactions.map(\.id) == next.newTransactions.map(\.id))
        #expect(restored.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        #expect(history.compactMap(\.fingerprint).count == 2)
    }
}

extension CenteredPlaceTests {
    /// Считаем повторы независимо от реализации планировщика. После прямых
    /// совпадений оставшиеся короткие ключи покрывают столько же полных строк.
    @Test("Кратность полных и коротких покупок сохраняется при перестановке и повторе")
    func varyingCounts() throws {
        var short = Self.rows[1]
        short.place.removeFirst()
        let full = try Fixture.parse(Self.pdf(split: true))
        let complete = try #require(full.rows.last)
        let shortened = try Fixture.parse(Self.pdf(split: false, rows: [Self.rows[0], short]))
        let partial = try #require(shortened.rows.last)
        func file(_ a: Int, _ b: Int) -> ParsedStatement {
            var result = full
            result.rows = [full.rows[0]] + Array(repeating: complete, count: a) + Array(repeating: partial, count: b)
            result.closingBalance = Money(minorUnits: 8_800 - Int64(a + b) * 1_700, currency: .byn)
            return result
        }
        for savedFull in 0...2 {
            for savedShort in 1...2 {
                let initial = plan(file(savedFull, savedShort)).newTransactions
                for newFull in 1...4 {
                    for newShort in 0...2 {
                        let current = file(newFull, newShort)
                        var reverse = current
                        reverse.rows.reverse()
                        let duplicates = 1 + min(savedFull, newFull) + min(savedShort, newShort)
                        let count = min(max(0, savedShort - newShort), max(0, newFull - savedFull))
                        let warnings: [ParseWarning.Reason] = count == 0 ? [] : [.deferredTransactions(count: count)]
                        let additions = current.rows.count - duplicates - count
                        for first in [current, reverse] {
                            let next = plan(first, initial)
                            #expect(next.duplicates == duplicates)
                            #expect(next.statement.warnings.map(\.reason) == warnings)
                            #expect(next.newTransactions.count == additions)
                            let history = initial + next.newTransactions
                            #expect(Set(history.compactMap(\.fingerprint)).count == history.count)
                            for repeated in [current, reverse] {
                                let again = plan(repeated, history)
                                #expect(again.duplicates == duplicates + additions)
                                #expect(again.statement.warnings.map(\.reason) == warnings)
                                #expect(again.newTransactions.isEmpty)
                            }
                        }
                    }
                }
            }
        }
    }
}
