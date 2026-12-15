import Foundation

/// Разбор сумм в форматах выписок: `1 234,56`, `-12.30`, `1,234.56`, `+15,00`, `- 11.45`, `−5,00`.
///
/// Строка проверяется целиком: если после нормализации осталось что-то кроме знака,
/// цифр и одного десятичного разделителя, возвращается `nil`, а не числовой префикс.
public enum AmountParser {
    public static func decimal(from string: String) -> Decimal? {
        var text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        // Пробелы-разделители тысяч и пробел между знаком и числом (`- 11.45` у БНБ):
        // обычный, неразрывный, узкий неразрывный.
        text.removeAll { $0 == " " || $0 == "\u{00A0}" || $0 == "\u{202F}" }
        // Юникодный минус и дефисы, которые попадаются в PDF вместо `-`.
        text = String(text.map { minusLookalikes.contains($0) ? "-" : $0 })
        guard !text.isEmpty else { return nil }

        let lastComma = text.lastIndex(of: ",")
        let lastDot = text.lastIndex(of: ".")
        if let lastComma, let lastDot {
            // Десятичный разделитель — тот, что правее; второй разделяет тысячи.
            // Не удаляем разделитель из повреждённой «1,23.45». Иначе
            // получится другой платёж на «123.45» без единого предупреждения.
            if lastComma > lastDot {
                guard text.wholeMatch(of: /[+-]?[0-9]{1,3}(?:\.[0-9]{3})+,[0-9]+/) != nil else { return nil }
                text.removeAll { $0 == "." }
                text = text.replacingOccurrences(of: ",", with: ".")
            } else {
                guard text.wholeMatch(of: /[+-]?[0-9]{1,3}(?:,[0-9]{3})+\.[0-9]+/) != nil else { return nil }
                text.removeAll { $0 == "," }
            }
        } else if lastComma != nil {
            text = text.replacingOccurrences(of: ",", with: ".")
        }
        // Decimal читает префикс. Unicode-класс \d принимает и «12٢», а Decimal
        // остановится после «12». Проверяем все символы, включая единственный знак.
        guard text.wholeMatch(of: /[+-]?[0-9]+(?:\.[0-9]+)?/) != nil else { return nil }
        if text.hasPrefix("+") { text.removeFirst() }

        // У Decimal гарантированы 38 значащих цифр. Более длинная мантисса может
        // округлиться ещё до проверки точности в денежных единицах.
        if text.utf8.count > 38 {
            let digits = text.filter(\.isNumber)
            let significant = digits.drop(while: { $0 == "0" }).reversed().drop(while: { $0 == "0" })
            guard significant.count <= 38 else { return nil }
        }
        return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static let minusLookalikes: Set<Character> = ["\u{2212}", "\u{2012}", "\u{2013}", "\u{2014}", "\u{FE63}", "\u{FF0D}"]
}
