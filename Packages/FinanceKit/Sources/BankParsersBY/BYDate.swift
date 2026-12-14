import Domain
import Foundation

/// Даты в выписках белорусских банков: всегда по времени Минска.
enum BYDate {
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = ExchangeRateKey.minsk
        return calendar
    }

    /// `dd.MM.yyyy`
    static func date(_ text: String) -> Date? {
        guard let match = text.wholeMatch(of: /(\d{2})\.(\d{2})\.(\d{4})/) else { return nil }
        return date(year: match.3, month: match.2, day: match.1)
    }

    /// `dd.MM.yyyy HH:mm` или `dd.MM.yyyy HH:mm:ss`
    static func dateTime(_ text: String) -> Date? {
        guard let match = text.wholeMatch(of: /(\d{2})\.(\d{2})\.(\d{4}) (\d{2}):(\d{2})(?::(\d{2}))?/) else { return nil }
        return date(year: match.3, month: match.2, day: match.1,
                    hour: match.4, minute: match.5, second: match.6 ?? "00")
    }

    /// Calendar может перенести 30 февраля на март или сдвинуть несуществующий местный час.
    /// Принимаем дату, только если в Минске она даёт ровно те же компоненты.
    static func date(
        year: Substring, month: Substring, day: Substring,
        hour: Substring = "00", minute: Substring = "00", second: Substring = "00"
    ) -> Date? {
        guard let year = Int(year), let month = Int(month), let day = Int(day),
              let hour = Int(hour), let minute = Int(minute), let second = Int(second)
        else { return nil }
        let calendar = Self.calendar
        let input = DateComponents(timeZone: calendar.timeZone, year: year, month: month, day: day,
                                   hour: hour, minute: minute, second: second)
        guard let date = calendar.date(from: input),
              calendar.dateComponents([.timeZone, .year, .month, .day, .hour, .minute, .second], from: date) == input
        else { return nil }
        return date
    }
}
