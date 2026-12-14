import Foundation

extension AnswerFeedback {
    /// Never grade a derivation, round an approximation or infer a missing unit
    /// from context. A clearly requested single measurement and an exact scale
    /// change can be checked without relying on a model's arithmetic.
    private func equivalentQuantity(question: String, solution: String, answer: String) -> Self? {
        guard verdict == .partial || verdict == .correct,
              let ask = question.range(of: #"(求|计算|为多少|是多少)[^，。？！,?!]{0,20}[。？?]?$"#,
                                       options: .regularExpression),
              question.range(
                of: #"单位|换算|保留|精确|有效数字|约为|估算|理由|解释|写出|步骤|(?:计算|写|列|解题)过程|推导|证明|说明|分别|格式|填空|___|＿＿|用\S{1,6}表[示达]|以.{1,12}(?:计|表[示达])"#,
                options: .regularExpression) == nil,
              question.filter({ "?？".contains($0) }).count <= 1,
              let a = Quantity(answer), let b = Quantity(solution),
              !question[ask].contains(a.unit), !question[ask].contains(b.unit),
              a.dimension == b.dimension, a.unit != b.unit, a.value == b.value
        else { return nil }
        return Self(verdict: .correct, comment: "换算后，\(answer) 与参考答案 \(solution) 表示相同的量。")
    }

    /// A model sometimes explicitly praises spelling after missing an accent.
    /// A narrow check on French output can call attention to that discrepancy.
    /// Do not equate general translations, change an uncertain or negative verdict,
    /// or penalize alternative circumflex spellings such as connaitre/connaître.
    func checked(question: String, solution: String, answer: String) -> Self {
        if let quantity = equivalentQuantity(question: question, solution: solution, answer: answer) {
            return quantity
        }
        guard verdict == .correct, question.contains("法语") || question.localizedCaseInsensitiveContains("en français")
        else { return self }
        func letters(_ text: String) -> String {
            Exercise.fold(text).precomposedStringWithCanonicalMapping
        }
        let original = letters(solution)
        let typed = letters(answer)
        guard !original.isEmpty, original != typed, original.count == typed.count else { return self }
        let missing = zip(original, typed).filter(!=)
        guard missing.allSatisfy({ expected, actual in
            let components = String(expected).decomposedStringWithCanonicalMapping.unicodeScalars
            guard components.count == 2, let base = components.first, (97...122).contains(base.value),
                  let mark = components.last, [0x0300, 0x0301, 0x0327].contains(mark.value)
            else { return false }
            return Character(String(base)) == actual
        }), let example = missing.first else { return self }
        return Self(verdict: .partial,
                    comment: "和参考写法相比，这里少了变音符号。请核对「\(example.1)」和「\(example.0)」的拼写与词义。")
    }
}

/// Single decimal quantities only. Integer scale factors keep comparisons exact.
/// Standard atmosphere conversion per NIST, Pressure and Gas Flow Unit Conversions.
private struct Quantity {
    let dimension: Int
    let value: Decimal
    let unit: String

    private static let scales: [[String: Int]] = [
        ["mm": 1, "毫米": 1, "cm": 10, "厘米": 10, "m": 1_000, "米": 1_000, "km": 1_000_000, "千米": 1_000_000],
        ["mm²": 1, "平方毫米": 1, "cm²": 100, "平方厘米": 100, "m²": 1_000_000, "平方米": 1_000_000],
        ["mL": 1, "毫升": 1, "cm³": 1, "立方厘米": 1, "L": 1_000, "升": 1_000, "m³": 1_000_000, "立方米": 1_000_000],
        ["mg": 1, "毫克": 1, "g": 1_000, "克": 1_000, "kg": 1_000_000, "千克": 1_000_000],
        ["ms": 1, "毫秒": 1, "s": 1_000, "秒": 1_000, "min": 60_000, "分钟": 60_000, "h": 3_600_000, "小时": 3_600_000],
        ["mA": 1, "毫安": 1, "A": 1_000, "安培": 1_000],
        ["mV": 1, "毫伏": 1, "V": 1_000, "伏": 1_000, "伏特": 1_000],
        ["Pa": 1, "帕": 1, "帕斯卡": 1, "kPa": 1_000, "千帕": 1_000, "bar": 100_000, "atm": 101_325],
    ]

    init?(_ text: String) {
        let input = text.trimmingCharacters(in: .whitespaces)
        guard input.count <= 36,
              let prefix = input.range(of: #"^[+-]?[0-9]{1,12}(?:\.[0-9]{1,12})?"#, options: .regularExpression),
              let number = Decimal(string: String(input[prefix]), locale: Locale(identifier: "en_US_POSIX"))
        else { return nil }
        let name = String(input[prefix.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard let i = Self.scales.firstIndex(where: { $0[name] != nil }), let scale = Self.scales[i][name] else { return nil }
        unit = name
        dimension = i
        value = number * Decimal(scale)
    }
}
