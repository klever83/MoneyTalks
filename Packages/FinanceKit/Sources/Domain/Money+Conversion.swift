import Foundation

extension Money {
    /// Сумма дневных пересчётов в минимальных единицах одной валюты.
    /// При большом курсе даже Int128 может не вместить один день до возврата.
    /// Складываем по десятичным разрядам со знаком. В каждом не более
    /// 10 × Int.max по модулю, число разрядов ограничено точностью и порядком Decimal.
    package struct ConversionSum {
        private var columns: [Int128] = [0]
        private var valid = true
        /// Хотя бы одна ненулевая сумма после объединения возвратов
        /// оказалась меньше половины минимальной единицы целевой валюты.
        package private(set) var hasRoundedToZero = false

        /// Начинает суммирование с нуля.
        package init() {}

        /// Прибавляет дневную сумму, округляя половину минимальной единицы от нуля.
        /// Делим целые мантиссы после умножения. Для трёх копеек при курсе 1/6
        /// деление курсов в Decimal заранее дало бы чуть меньше половины копейки.
        package mutating func add(
            _ units: Int128, from source: Currency, to target: Currency,
            sourceRate: Decimal, targetRate: Decimal
        ) {
            guard sourceRate.isFinite, sourceRate > 0, targetRate.isFinite, targetRate > 0,
                  (0...127).contains(source.minorUnitDigits), (0...127).contains(target.minorUnitDigits),
                  let numerator = UInt128(sourceRate.significand.description),
                  let divisor = UInt128(targetRate.significand.description), divisor != 0 else {
                valid = false
                return
            }
            let sign: Int128 = units < 0 ? -1 : 1
            let shift = sourceRate.exponent - targetRate.exponent + target.minorUnitDigits - source.minorUnitDigits
            let product = units.magnitude.multipliedFullWidth(by: numerator)
            var (high, carry) = product.high.quotientAndRemainder(dividingBy: divisor)
            var (low, remainder) = divisor.dividingFullWidth((carry, product.low))

            var hasWholeUnits = false
            // При сдвиге вправо часть дробных цифр становится целыми.
            for index in (0..<max(0, shift)).reversed() {
                let digit = divisor.dividingFullWidth(remainder.multipliedFullWidth(by: 10))
                if digit.quotient != 0 { hasWholeUnits = true }
                addDigit(sign * Int128(digit.quotient), at: index)
                remainder = digit.remainder
            }
            var roundUp = shift >= 0 && remainder >= divisor - remainder

            // Целую часть разбираем от младшего разряда. При сдвиге влево
            // округление определяет первая цифра за запятой.
            var index = shift
            while high != 0 || low != 0 {
                (high, carry) = high.quotientAndRemainder(dividingBy: 10)
                (low, remainder) = UInt128(10).dividingFullWidth((carry, low))
                if index == -1 { roundUp = remainder >= 5 }
                if index >= 0 {
                    hasWholeUnits = true
                    addDigit(sign * Int128(remainder), at: index)
                }
                index += 1
            }
            if roundUp { columns[0] += sign }
            if units != 0 && !hasWholeUnits && !roundUp { hasRoundedToZero = true }
        }

        private mutating func addDigit(_ digit: Int128, at index: Int) {
            while columns.count <= index { columns.append(0) }
            columns[index] += digit
        }

        /// После всех возвратов учитывает исходную сумму в основной валюте.
        /// При ошибке курса или переполнении возвращает nil, без частичной суммы.
        package func minorUnits(adding native: Int128 = 0) -> Int128? {
            guard valid else { return nil }
            var value: Int128 = 0
            for column in columns.reversed() {
                let scaled = value.multipliedReportingOverflow(by: 10)
                let sum = scaled.partialValue.addingReportingOverflow(column)
                guard !scaled.overflow, !sum.overflow else { return nil }
                value = sum.partialValue
            }
            let result = value.addingReportingOverflow(native)
            return result.overflow ? nil : result.partialValue
        }
    }
}
