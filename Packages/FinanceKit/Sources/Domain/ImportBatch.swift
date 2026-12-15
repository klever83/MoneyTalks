import Foundation

/// Партия импорта: одна загруженная выписка. Её операции помечены `importBatchID`,
/// и партию можно откатить целиком.
public struct ImportBatch: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var accountID: Account.ID
    public var bankName: String
    public var fileName: String
    /// SHA-256 содержимого файла: повторная загрузка того же файла распознаётся до превью.
    public var fileHash: String?
    public var period: DateInterval?
    public var importedAt: Date
    /// Новые операции выписки (без вторых сторон снятия наличных).
    public var transactionCount: Int
    /// Точные повторы и строки, которые пользователь признал уже учтёнными.
    public var duplicateCount: Int
    /// Начальный остаток до замены, в минимальных единицах валюты счёта.
    /// При откате предшествующей партии сюда переходит её прежняя сумма.
    public var previousOpeningBalanceMinor: Int64?
    /// Начальный остаток, который поставил импорт. Откат возвращает прежний, только если остаток
    /// с тех пор не менялся: иначе его поменял более поздний импорт или пользователь, и это значение новее.
    public var appliedOpeningBalanceMinor: Int64?

    /// В истории отличаем замену остатка без новых строк от партии с выбором повторов.
    /// Оба значения уже входят в резервную копию вместе с данными отката.
    package var isOpeningBalanceCorrection: Bool {
        transactionCount == 0 && previousOpeningBalanceMinor != nil && appliedOpeningBalanceMinor != nil
    }

    /// Импорт создал счёт: при откате можно предложить удалить и его.
    public var createdAccount: Bool
    public var rolledBackAt: Date?

    public init(
        id: UUID,
        accountID: Account.ID,
        bankName: String,
        fileName: String,
        fileHash: String? = nil,
        period: DateInterval? = nil,
        importedAt: Date = .now,
        transactionCount: Int,
        duplicateCount: Int = 0,
        previousOpeningBalanceMinor: Int64? = nil,
        appliedOpeningBalanceMinor: Int64? = nil,
        createdAccount: Bool = false,
        rolledBackAt: Date? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.bankName = bankName
        self.fileName = fileName
        self.fileHash = fileHash
        self.period = period
        self.importedAt = importedAt
        self.transactionCount = transactionCount
        self.duplicateCount = duplicateCount
        self.previousOpeningBalanceMinor = previousOpeningBalanceMinor
        self.appliedOpeningBalanceMinor = appliedOpeningBalanceMinor
        self.createdAccount = createdAccount
        self.rolledBackAt = rolledBackAt
    }

    /// Для счёта без банка и пересекающихся форматов проверяем все действующие партии файла.
    /// Только одна из них должна содержать операции. Все строки периода должны
    /// принадлежать именно ей. Исправление остатка само источником операций не служит.
    package static func confirmsSource(
        in batches: [ImportBatch], bankName: String, accountID: Account.ID, rows: Set<FinanceTransaction>
    ) -> Bool {
        let sources = batches.filter { $0.rolledBackAt == nil && $0.transactionCount > 0 }
        guard sources.count == 1, let source = sources.first, source.fileHash?.isEmpty == false,
              source.bankName == bankName, source.accountID == accountID,
              source.transactionCount == rows.count, source.duplicateCount == 0 else { return false }
        return rows.allSatisfy { $0.accountID == accountID && $0.importBatchID == source.id }
    }

    /// Единый критерий для предупреждения в превью и повторной проверки перед записью.
    package static func overlaps(
        in batches: [ImportBatch], accounts: [Account], bankName: String, currency: Currency, period: DateInterval
    ) -> [ImportBatch] {
        let candidates = Set(accounts.filter {
            $0.currency == currency && $0.deletedAt == nil
        }.map(\.id))
        // По счёту банк может указывать только день, а по контракту — ещё и время.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = ExchangeRateKey.minsk
        return batches.filter { batch in
            guard batch.bankName == bankName, batch.rolledBackAt == nil,
                  batch.transactionCount > 0, candidates.contains(batch.accountID),
                  let other = batch.period else { return false }
            return calendar.startOfDay(for: period.start) <= other.end
                && calendar.startOfDay(for: other.start) <= period.end
        }
    }
}

/// Состояние одного файла при открытии превью. Для выбора счёта нужна только последняя
/// видимая партия. Для записи нужна и история, иначе импорт с последующим откатом
/// неотличим от отсутствия импорта, а удаление счёта скрывает новую партию.
public struct ImportFileSnapshot: Equatable, Sendable {
    public let fileHash: String
    /// Все действующие партии на неудалённых счетах, от новой к старой. Для исправления
    /// остатка нужна вся эта выборка, чтобы подтвердить единственную партию с операциями.
    public let activeBatches: [ImportBatch]
    /// Включает и недоступного получателя (наличные или другую валюту) для предупреждения.
    public var latest: ImportBatch? { activeBatches.first }
    private let history: Set<ImportBatch>
    private let recipients: Set<Account>

    /// Партии и их получатели должны быть прочитаны в одной транзакции.
    /// Учитываем изменения получателей неотменённых партий, включая мягкое удаление.
    /// После отката правки прежнего счёта больше не влияют на повторное открытие файла.
    public init(fileHash: String, batches: [ImportBatch], accounts: [Account]) {
        self.fileHash = fileHash
        history = Set(batches.filter { $0.fileHash == fileHash })
        let active = history.filter { $0.rolledBackAt == nil }
        let ids = Set(active.map(\.accountID))
        recipients = Set(accounts.filter { ids.contains($0.id) })
        let visible = Set(recipients.filter { $0.deletedAt == nil }.map(\.id))
        activeBatches = active.filter { visible.contains($0.accountID) }.sorted {
            if $0.importedAt != $1.importedAt { return $0.importedAt > $1.importedAt }
            return $0.id.uuidString > $1.id.uuidString
        }
    }
}

/// Признаки возможного повтора между форматами. Равенство ключей позволяет
/// предложить пару, но исключать её можно только по решению пользователя.
package struct PostingKey: Hashable, Sendable {
    package let amount: Money
    package let day: Date

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = ExchangeRateKey.minsk
        return calendar
    }()

    /// У старых импортов нет даты проведения. Дата покупки вместо неё ненадёжна.
    package init?(_ row: FinanceTransaction) {
        guard let date = row.postedAt, row.deletedAt == nil, !row.isPending,
              row.source == .imported, !row.amount.isZero else { return nil }
        amount = row.amount
        day = Self.calendar.startOfDay(for: date)
    }
}
