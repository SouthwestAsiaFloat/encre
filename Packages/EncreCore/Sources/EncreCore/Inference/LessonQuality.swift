import Foundation

/// Apply the same checks to model proposals, rule supplements and offline cards.
/// A personal reminder, title or unresolved guess is not a reliable study assertion.
enum LessonQuality {
    static func excluded(_ source: String) -> Bool {
        let text = NoteFact.normalize(source).lowercased()
        if text.isEmpty { return true }
        let hasTeachingMarker = ["=", "＝", "译", "表示", "意思", "例句", "意为", "是指", "说法", " means "]
            .contains(where: text.contains)
        if text.range(
            of: #"^(notes?|journal|carnet|课程|日期|笔记|课堂记录|上课时间)\s*[:：\-]?\s*\d{1,4}([/\-.年月日:：]\d{0,4}){1,3}$"#,
            options: .regularExpression) != nil { return true }
        if !hasTeachingMarker {
            if ["reminder", "à revoir ", "à faire ", "don't forget ", "remember to ", "next time ",
                "下次", "改天", "别忘", "记得", "课后", "下课", "待确认", "下周", "明天", "后天", "今晚"]
                .contains(where: { text.hasPrefix($0) && text.count > $0.count }) { return true }
            if ["别忘了", "记得把", "提醒我", "我以为", "我一直以为", "我抄成", "我猜", "听混了",
                "not sure", "i thought ", "i guess ", "je crois que "].contains(where: text.contains)
                && !["更正", "订正", "应为", "其实", "实际上", "correction"].contains(where: text.contains) {
                return true
            }
            if text.range(
                of: #"^(notes?|journal|carnet|cours)(\s+du)?\s+(lundi|mardi|mercredi|jeudi|vendredi|samedi|dimanche)$"#,
                options: .regularExpression) != nil { return true }
        }
        return false
    }

    /// Avoid turning two independent clauses into a false association just because
    /// both phrases occur somewhere in the same line. Leave real continuations intact.
    static func related(cue: String, answer: String, in text: String) -> Bool {
        let parts = text.split { "；;，,。.！!".contains($0) }
        guard parts.count > 1, text.contains(cue), text.contains(answer),
            !parts.contains(where: { $0.contains(cue) && $0.contains(answer) })
        else { return true }
        func assertion(_ part: Substring) -> Bool {
            [" = ", "是", "指", "表示", "意为", "译为", " means ", " est ", " is "].contains(where: part.contains)
        }
        let heads = parts.filter { $0.contains(cue) && assertion($0) }
        let tails = parts.filter { $0.contains(answer) && assertion($0) }
        return heads.isEmpty || tails.isEmpty
    }

    static func meaningfulPrompt(_ text: String) -> Bool {
        let visible = text.replacingOccurrences(of: "＿＿＿", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
        guard visible.contains(where: { $0.isNumber || $0.isLetter }) else { return false }
        return !["le", "la", "les", "un", "une", "des", "the", "a", "an",
                 "老师说", "课上说", "他写道", "我记得", "今天学了", "示例", "例句", "the teacher said",
                 "il dit", "elle dit", "exemple", "example"].contains(visible)
    }
}
