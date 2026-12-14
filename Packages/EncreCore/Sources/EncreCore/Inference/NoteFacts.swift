import Foundation

/// An extractive relation. Its cue and answer identify the knowledge independently of stroke IDs.
/// Keep accents and mathematical operators. A normalization used for search would conflate où / ou.
struct NoteFact: Codable, Sendable {
    let cue: String
    let answer: String
    let evidence: Evidence
    let correction: Bool

    // Absent on Build 9 proofs. Only a validated model point carries its own question.
    var recall: String?
    var generator: GenerationMethod?
    // Keep the quoted anchor in answer, even when the solution is a new utterance.
    var exercise: Exercise?
    var displayedAnswer: String { exercise?.solution ?? answer }
    var method: GenerationMethod { recall == nil ? .pairing : (generator ?? .device) }
    var prompt: String { recall ?? (cue.contains("＿＿＿") ? cue : cue + " ＝ ＿＿＿") }

    static func normalize(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".。!！ "))
    }

    var topic: String { Self.normalize(cue) }
    var meaning: String {
        // The writer may explicitly supply synonymous glosses in either order.
        guard answer.allSatisfy({ Self.han($0) || "/／、 ".contains($0) }) else {
            return Self.normalize(answer)
        }
        return answer.components(separatedBy: CharacterSet(charactersIn: "/／、"))
            .map(Self.normalize).sorted().joined(separator: "/")
    }

    private static let separators = [
        "→", "⇒", "=", "＝", "：", ":", " — ", " – ", " - ", " means ", "指的是", "是指", "表示", "意为",
    ]
    private static let labels = ["例句", "翻译", "笔记", "语法", "注意", "单词", "例", "Example", "Ex."]
    private static let skip = [
        "next class", "reminder", "homework", "deadline", "todo", "待办", "提醒", "作业", "明天", "复习计划", "日期",
        "时间", "page ", "第几页", "练习", "备注", "课后", "问题", "http", "答案待查",
    ]

    static func ignore(_ text: String) -> Bool {
        let lower = trim(text).lowercased()
        return skip.contains(where: lower.hasPrefix) || lower.contains("??") || lower.contains("？？")
            || lower.contains("待查") || lower.contains("不确定") || lower.contains("�")
            || (!lower.isEmpty && !lower.contains(where: \.isLetter))
    }

    private static func trim(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func han(_ c: Character) -> Bool { ("\u{3400}"..."\u{9fff}").contains(c) }

    /// Two fragments must be mutually unambiguous. A separated margin gloss needs either an
    /// explicit connector or a script change on the same baseline. No cross-page inference.
    static func grouped(_ notes: [StudyInput], allowShortGloss: Bool = false) -> [StudyInput] {
        var pairs = [Int: Int]()
        let ordered = notes.sorted { $0.evidence.focus.region.x < $1.evidence.focus.region.x }
        let available = ordered.map { item in
            let text = trim(item.evidence.focus.text)
            let possibleGloss = allowShortGloss && text.count <= 2 && text.allSatisfy(han)
                && !LessonBatch.unsafe(text)
            guard !text.isEmpty, !ignore(text) || possibleGloss, !labels.contains(text) else { return false }
            if separators.contains(where: { text.hasSuffix(trim($0)) }) { return true }
            return !separators.contains(where: text.contains)
                && !(text.contains(where: han) && text.first.map { !han($0) } == true)
        }
        for i in ordered.indices where available[i] {
            let input = ordered[i]
            let left = input.evidence.focus
            let a = left.region
            let text = trim(left.text)
            let connector = separators.contains { text.hasSuffix(trim($0)) }
            let neighbors = ordered.indices.filter { j in
                guard j != i else { return false }
                let right = ordered[j].evidence.focus
                let b = right.region
                guard available[j] else { return false }
                let baseline = abs(b.midY - a.midY) < max(a.height, b.height) * 0.48
                let beside = baseline && b.x >= a.right - 0.01 && b.x - a.right < 0.23
                let below =
                    b.y >= a.y + a.height - 0.005 && b.y - a.y - a.height < 0.045
                    && abs(b.x - a.x) < 0.1
                if connector { return beside || below }
                return beside && !text.contains(where: han) && right.text.contains(where: han)
                    && text.count <= 36 && right.text.count <= 24
            }
            if neighbors.count == 1, let j = neighbors.first { pairs[i] = j }
        }
        let counts = Dictionary(grouping: pairs.values, by: { $0 })
        var used = Set<Int>()
        var merged = [StudyInput]()
        for (i, j) in pairs.sorted(by: { $0.key < $1.key }) {
            guard counts[j]?.count == 1, pairs[j] == nil, counts[i] == nil else { continue }
            let input = ordered[i]
            let left = input.evidence.focus
            let other = ordered[j]
            let pair = StudyInput(
                key: input.key + "/note/" + other.key,
                evidence: Evidence(
                    origin: .handwriting, focus: left, line: [], context: "", note: other.evidence.focus))
            guard !extract(pair).isEmpty else { continue }
            used.formUnion([i, j])
            merged.append(pair)
        }
        merged += ordered.indices.compactMap { used.contains($0) ? nil : ordered[$0] }
        return merged.sorted {
            let a = $0.evidence.focus.region
            let b = $1.evidence.focus.region
            return (a.y, a.x) < (b.y, b.x)
        }
    }

    static func leaks(_ cue: String, answer: String) -> Bool {
        if answer.count > 2 || answer.contains(where: han) {
            return cue.lowercased().contains(answer.lowercased())
        }
        return cue.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .contains(Substring(answer.lowercased()))
    }

    static func extract(_ input: StudyInput) -> [NoteFact] {
        let e = input.evidence
        guard e.origin == .handwriting else { return [] }
        let raw = e.focus.text
        guard !raw.utf8.contains(0), raw.count <= 500 else { return [] }
        let parts = raw.components(separatedBy: CharacterSet(charactersIn: ";；\n"))
        return parts.compactMap { part in
            var text = trim(part).trimmingCharacters(in: CharacterSet(charactersIn: "•· "))
            guard !text.isEmpty, !ignore(text), !text.contains("?"), !text.contains("？"),
                !text.contains("___"), text != "…"
            else { return nil }
            var correction = false
            for prefix in ["订正", "更正", "纠正", "修正", "Correction"] where text.hasPrefix(prefix) {
                correction = true
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(
                    in: CharacterSet(charactersIn: ":： "))
                break
            }
            for label in labels {
                if text.hasPrefix(label + "：") || text.hasPrefix(label + ":") {
                    text = trim(String(text.dropFirst(label.count + 1)))
                    break
                }
            }
            let left: String
            let right: String
            if let note = e.note, parts.count == 1 {
                left = text.trimmingCharacters(in: CharacterSet(charactersIn: "=＝→⇒:： "))
                right = trim(note.text)
            } else if let open = text.firstIndex(of: "["), let close = text.lastIndex(of: "]"),
                open < close, text.filter({ $0 == "[" || $0 == "]" }).count == 2
            {
                let context = text[..<open] + text[text.index(after: close)...]
                guard context.filter(\.isLetter).count >= 4 else { return nil }
                left = text.replacingCharacters(in: open...close, with: "＿＿＿")
                right = trim(String(text[text.index(after: open)..<close]))
            } else if var range = separators.compactMap({ text.range(of: $0) })
                .min(by: { $0.lowerBound < $1.lowerBound })
            {
                // In "A → B : process" the writer labelled a transition. Preserve
                // both endpoints as the cue instead of treating B as its definition.
                if ["→", "⇒"].contains(String(text[range])),
                    let label = text[range.upperBound...].firstIndex(where: { ":：".contains($0) }),
                    !trim(String(text[range.upperBound..<label])).isEmpty,
                    text[text.index(after: label)...].contains(where: \.isLetter) {
                    range = label..<text.index(after: label)
                }
                left = trim(String(text[..<range.lowerBound]))
                right = trim(String(text[range.upperBound...]))
            } else if let start = text.firstIndex(where: han), start > text.startIndex {
                // Bilingual shorthand, e.g. a French phrase followed by a Chinese gloss.
                left = trim(String(text[..<start]))
                right = trim(String(text[start...]))
                guard left.contains(where: \.isLetter), right.count <= 40,
                    left.last?.isLetter == true || left.last == ")" || left.last == "."
                else { return nil }
            } else {
                return nil
            }
            let cue = normalize(left)
            let value = normalize(right)
            guard (1...90).contains(cue.count), (1...140).contains(value.count),
                cue.contains(where: \.isLetter), value.contains(where: { $0.isLetter || $0.isNumber }),
                !value.utf8.contains(0), !value.hasSuffix("*"), !value.hasSuffix("~"),
                !labels.contains(cue), !ignore(cue),
                !value.contains("?"), !value.contains("？"), !value.contains("待查"),
                !leaks(cue, answer: value),
                !["=", "＝", "→", "⇒", ":", "："].contains(where: value.hasPrefix)
            else { return nil }
            return NoteFact(cue: left, answer: right, evidence: e, correction: correction)
        }
    }
}
