import Foundation
import StatementImport

/// Парсеры белорусских банков.
///
/// Каждый парсер пишется под настоящую выписку-образец, а тесты идут на обезличенных
/// фикстурах той же разметки (реальные выписки в репозиторий не попадают).
public enum BankParsersBY {
    public static let all: [any StatementParser] = [
        PriorbankParser(),
        BelarusbankParser(),
        AlfabankParser(),
        BNBBankParser(),
        BSBBankParser(),
        BelinvestbankParser(),
        OplatiParser(),
    ]

    public static let belarusbank = BankInfo(id: "by.belarusbank", name: "Беларусбанк", country: "BY")
    public static let alfabank = BankInfo(id: "by.alfabank", name: "Альфа-Банк", country: "BY")
    /// В обеих формах обороты периода включают проведённые покупки прошлых дней.
    public static let priorbank = BankInfo(
        id: "by.priorbank", name: "Приорбанк", country: "BY",
        hasOverlappingFormats: true, usesPostingDatesForBalance: true
    )
    public static let bnb = BankInfo(id: "by.bnb", name: "БНБ-Банк", country: "BY")
    public static let bsb = BankInfo(id: "by.bsb", name: "БСБ Банк", country: "BY")
    public static let belinvestbank = BankInfo(id: "by.belinvestbank", name: "Белинвестбанк", country: "BY")
    /// Электронный кошелёк Белинвестбанка: отдельный «банк», чтобы кошелёк не смешивался со счетами карт.
    public static let oplati = BankInfo(id: "by.oplati", name: "Оплати", country: "BY")

    /// Банки, выписки которых читаются: список на экране импорта. Берётся из парсеров,
    /// чтобы в нём не оказалось банка без парсера.
    public static var banks: [BankInfo] {
        var seen: Set<String> = []
        return all.map(\.bank).filter { seen.insert($0.id).inserted }
    }

    /// Если банк ещё не провёл операции, в следующую выписку нужно включить последний день этой.
    static func pendingWarning(count: Int, periodEnd: Date?) -> ParseWarning {
        ParseWarning(reason: .blockedAmounts(count: count, periodEnd: periodEnd))
    }

    /// Предупреждение, когда в выписке не нашлось остатков или оборотов для сверки.
    static let noCheckWarning = ParseWarning(reason: .noReconciliation)
}
