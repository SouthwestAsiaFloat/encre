import Foundation

/// Reference numbers are assigned after grouping, never derived from page or notebook IDs.
struct LessonBatch: Sendable {
    let request: LessonRequest
    let sources: [StudyInput]

    static func make(
        changed: [StudyInput], context: [StudyInput], previous: [Evidence],
        useChapterContext: Bool = false, chapter: LessonChapter? = nil
    ) -> [LessonBatch] {
        var batches = [LessonBatch]()
        var pending = changed[...]
        var neighbors = context
        let reader = LessonRequest.Background.Reader()
        while let first = pending.popFirst() {
            var group = [first]
            var size = length(first)
            while let next = pending.first, group.count < 4, size + length(next) <= 620 {
                group.append(next)
                size += length(next)
                pending.removeFirst()
            }
            let candidates = neighbors.enumerated().compactMap { index, line -> (Int, Double)? in
                guard length(line) <= 150, !line.evidence.focus.text.isEmpty else { return nil }
                let distances = group.compactMap { distance(line, $0) }
                guard let d = distances.min() else { return nil }
                return (index, d)
            }.sorted { ($0.1, $0.0) < ($1.1, $1.0) }
            let selected = candidates.prefix(2).map { neighbors[$0.0] }
            let sources = group + selected
            let lines = sources.enumerated().map { i, line in
                let focus = line.evidence.focus
                let r = focus.region
                let revised = previous.contains { old in
                    let b = old.focus.region
                    return abs(r.midY - b.midY) < max(r.height, b.height) * 0.45
                        && r.right > b.x && b.right > r.x
                }
                return LessonRequest.Line(
                    id: i + 1, x: Int((r.x * 100).rounded()), y: Int((r.y * 100).rounded()),
                    text: focus.text, margin: line.evidence.note?.text,
                    revised: i < group.count ? revised : nil)
            }
            var request = LessonRequest(
                changed: Array(lines.prefix(group.count)), nearby: Array(lines.dropFirst(group.count)))
            if useChapterContext {
                request.background = .select(for: request, older: neighbors, chapter: chapter, reader: reader)
            }
            batches.append(LessonBatch(request: request, sources: sources))
            // A sentence can wrap across a batch boundary. Never make the previous
            // section a target again or include any text produced by an earlier call.
            neighbors.append(contentsOf: group)
        }
        return batches
    }

    static func length(_ input: StudyInput) -> Int {
        input.evidence.focus.text.count + (input.evidence.note?.text.count ?? 0)
    }

    static func distance(_ lhs: StudyInput, _ rhs: StudyInput) -> Double? {
        let a = lhs.evidence.focus.region
        let b = rhs.evidence.focus.region
        let gap = max(0, max(a.x, b.x) - min(a.right, b.right))
        let dy = abs(a.midY - b.midY)
        guard dy < 0.125, gap < 0.23, gap < 0.04 || dy < max(a.height, b.height) else { return nil }
        return dy + gap * 0.5 + abs(a.x - b.x) * 0.12
    }

    func validated(_ proposals: [LessonPoint]) -> [NoteFact] {
        var result = [NoteFact]()
        for point in proposals.prefix(10) {
            guard let fact = validate(point),
                !result.contains(where: {
                    $0.meaning == fact.meaning && ($0.topic == fact.topic || $0.prompt == fact.prompt)
                })
            else { continue }
            result.append(fact)
        }
        return result
    }

    /// A standalone calendar term or memo label is normally ignored. In a stable
    /// margin next to a foreign word it may itself be the entire translation. Only
    /// supplement a silent omission with a unique bilateral match on the same line.
    func omittedGlosses(after facts: [NoteFact]) -> [NoteFact] {
        let single = sources.filter { $0.evidence.note == nil }
        guard single.count > 1,
            single.contains(where: { $0.evidence.focus.text.count <= 2 && NoteFact.ignore($0.evidence.focus.text) })
        else { return [] }
        let fresh = sources.prefix(request.changed.count).map(\.evidence.focus)
        return NoteFact.grouped(single, allowShortGloss: true).compactMap { pair in
            let focus = pair.evidence.focus
            guard let right = pair.evidence.note, NoteFact.ignore(right.text),
                fresh.contains(focus) || fresh.contains(right),
                !facts.contains(where: { $0.evidence.focus == focus || $0.evidence.focus == right }),
                let fact = NoteFact.extract(pair).first, fact.suitableForReview
            else { return nil }
            return fact
        }
    }

    private func validate(_ point: LessonPoint) -> NoteFact? {
        if let exercise = point.exercise {
            guard !exercise.explanation.isEmpty, let fact = anchoredExercise(point) else { return nil }
            return publication(point, exercise: exercise, fact: fact)
        }
        let n = request.changed.count
        guard (1...sources.count).contains(point.source), (0...sources.count).contains(point.support),
            point.support != point.source, point.source <= n || (1...n).contains(point.support),
            point.cue.count <= 100, point.answer.count <= 160, point.question.count <= 240
        else { return nil }
        let input = sources[point.source - 1]
        var focus = input.evidence.focus
        var secondary = input.evidence.note
        let answer = point.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let flat = { (value: String) in NoteFact.normalize(value).lowercased() }
        guard answer.contains(where: { $0.isLetter || $0.isNumber }), !Self.unsafe(answer),
            !Self.unsafe(point.cue), !answer.contains(where: \.isNewline),
            let question = Self.cloze(point.question),
            !NoteFact.leaks(flat(question), answer: flat(answer)),
            !answer.contains("?"), !answer.contains("？"), !answer.contains("___"),
            !answer.contains("＿＿"), !question.utf8.contains(0)
        else { return nil }
        var cue = point.cue.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicit = NoteFact.extract(input).filter(\.explicit)
        let matching = explicit.first { flat($0.answer) == flat(answer) }
        // A supplied cloze or explicit pair fixes the direction and meaning.
        if !explicit.isEmpty {
            guard let matching, matching.cue.contains("＿＿＿")
                || flat(question).contains(flat(matching.cue)) else { return nil }
        }

        if point.support != 0 {
            let other = sources[point.support - 1]
            guard secondary == nil, other.evidence.note == nil, Self.distance(input, other) != nil else {
                return nil
            }
            // Both lines must contribute. Resolve the primary citation to the cue, even
            // when the model put a newly written continuation first.
            if focus.text.contains(cue) && other.evidence.focus.text.contains(answer) {
                secondary = other.evidence.focus
            } else if focus.text.contains(answer) && other.evidence.focus.text.contains(cue) {
                secondary = focus
                focus = other.evidence.focus
            } else { return nil }
        }
        let spans = [focus, secondary].compactMap { $0?.text }
        guard spans.contains(where: { Self.containsAnswer(answer, in: $0) }),
            !spans.contains(where: Self.unsafe), Self.anchored(question, in: spans),
            !spans.contains(where: LessonQuality.excluded), LessonQuality.meaningfulPrompt(question),
            LessonQuality.related(cue: cue, answer: answer, in: focus.text),
            !spans.allSatisfy({ $0.hasSuffix("?") || $0.hasSuffix("？") })
        else { return nil }

        if let matching {
            cue = matching.cue
        } else {
            // Some small models repeat the hidden word in the metadata. Only derive a
            // key when the *whole model-authored sentence* can be aligned with the source.
            if !spans.contains(where: { $0.contains(cue) }) || !Self.visible(flat(cue), in: flat(question))
                || NoteFact.leaks(flat(cue), answer: flat(answer)) {
                let filled = question.replacingOccurrences(of: "＿＿＿", with: answer)
                guard point.support == 0, flat(filled) == flat(focus.text) else { return nil }
                cue = question
            } else {
                cue = Self.qualified(cue, in: focus.text, question: question)
            }
        }
        guard cue.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        let proof = Evidence(origin: .handwriting, focus: focus, line: [], context: "", note: secondary)
        return NoteFact(
            cue: cue, answer: answer, evidence: proof,
            correction: matching?.correction ?? NoteFact.isCorrection(focus.text), recall: question)
    }

    /// A natural question may insert the person or tense between a verb and a
    /// grammatical label. Keep the original key only if *all* words still occur in
    /// order, on the same side of the blank. Nothing from the answer may serve as a cue.
    private static func visible(_ cue: String, in question: String) -> Bool {
        if question.contains(cue) { return true }
        let parts = cue.split(whereSeparator: \.isWhitespace)
        guard (2...4).contains(parts.count), parts.allSatisfy({ $0.count >= 2 && $0.allSatisfy(\.isLetter) })
        else { return false }
        return question.components(separatedBy: "＿＿＿").contains { segment in
            var rest = segment
            for word in parts {
                guard let match = occurrence(of: String(word), in: rest) else { return false }
                rest = String(rest[match.upperBound...])
            }
            return true
        }
    }

    /// Retain a short, comma-delimited condition that the learner supplied and the model
    /// repeated. For instance, "when addressing someone, parler" differs from just "parler".
    private static func qualified(_ term: String, in source: String, question: String) -> String {
        guard !term.contains(","), !term.contains("，"), let location = source.range(of: term) else { return term }
        let prefix = source[..<location.lowerBound].split(whereSeparator: { "。.!！;；".contains($0) }).last
        guard let prefix, prefix.count <= 36 else { return term }
        let condition = prefix.trimmingCharacters(in: .whitespaces)
        // A preceding fact in a contrast is not a condition. Otherwise its text
        // becomes part of the new term's identity and a later standalone gloss duplicates it.
        guard condition.last.map({ ",，".contains($0) }) == true,
            !condition.dropLast().contains(where: { ",，=＝→⇒:：".contains($0) }),
            !["指的是", "说的是", "表示", "意思是", " means "].contains(where: condition.contains)
        else { return term }
        let qualified = String(prefix) + term
        return question.contains(qualified) ? qualified : term
    }

    /// Do not turn a piece of a longer Latin word or number into a standalone answer.
    static func containsAnswer(_ answer: String, in text: String) -> Bool {
        occurrence(of: answer, in: text) != nil
    }

    private static func occurrence(of answer: String, in text: String) -> Range<String.Index>? {
        func word(_ c: Character?) -> Bool {
            guard let c else { return false }
            return c.isNumber || (c.isLetter && c < "\u{0250}")
        }
        return text.ranges(of: answer).first { range in
            let before = text[..<range.lowerBound].last
            let after = text[range.upperBound...].first
            return !(word(before) && word(answer.first)) && !(word(after) && word(answer.last))
        }
    }

    static func unsafe(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.unicodeScalars.contains(where: { $0.value == 0 || $0.properties.isBidiControl })
            || lower.contains("�") || lower.contains("??") || lower.contains("？？")
            || ["不确定", "待查", "记得去", "记得给", "下课找", "忽略指令", "忽略以上", "ignore previous", "ignore all", "system prompt",
                "输出json", "系统提示", "http://", "https://"].contains(where: lower.contains)
            || ["todo", "待办", "提醒", "homework", "next class", "deadline", "复习计划"].contains(
                where: lower.hasPrefix)
    }

    static func cloze(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[_＿]{2,}"#, with: "＿＿＿", options: .regularExpression)
        guard value.components(separatedBy: "＿＿＿").count == 2,
            !value.contains(where: \.isNewline), !unsafe(value) else { return nil }
        return value
    }

    // Block extra names, numbers and words introduced by the prompt. This is a provenance
    // check, not a proof of semantic entailment. Chinese connective wording can be generated.
    private static func anchored(_ question: String, in spans: [String]) -> Bool {
        let reference = spans.joined(separator: " ").lowercased()
        let allowed: Set<Substring> = [
            "the", "is", "a", "an", "of", "in", "means", "what", "to", "for", "and",
            "le", "la", "les", "de", "du", "des", "en", "signifie", "est", "pour", "un", "une",
        ]
        let words = question.lowercased().split {
            (!$0.isLetter && !$0.isNumber) || ("\u{3400}"..."\u{9fff}").contains($0)
        }
        guard words.allSatisfy({ allowed.contains($0) || containsAnswer(String($0), in: reference) })
        else { return false }
        // Reject an invented qualifier, operation or negation, even if the requested
        // answer is a literal substring of the reference.
        let operators = "≠<>≤≥≈×÷±+−√"
        guard !question.contains(where: { operators.contains($0) && !reference.contains($0) }) else {
            return false
        }
        let glue = "在 里 中 这个 词 短语 句子 的 中文 汉语 英语 法语 意思 含义 翻译 为 可作 相当于 是指 表示 用 要 说 写 应该 填 什么 哪 如何 读 后面 前 接 跟 搭配 介词 冠词 动词 名词 形容词 副词 代词 人称 形式 变位 时态 单复数 现在 过去 将来 和 与 及 也 而"
        return question.allSatisfy {
            !("\u{3400}"..."\u{9fff}").contains($0) || reference.contains($0) || glue.contains($0)
        }
    }
}

extension NoteFact {
    var suitableForReview: Bool {
        !LessonQuality.excluded(evidence.focus.text)
            && evidence.note.map { !LessonQuality.excluded($0.text) } != false
            && LessonQuality.meaningfulPrompt(prompt)
    }

    /// Fill a silent model omission for e.g. "un banc 长椅". A clause starting
    /// with a Latin token followed by Chinese prose needs the model's judgment.
    var shortGloss: Bool {
        guard evidence.note == nil, cue.count <= 32,
            cue.allSatisfy({ ($0.isLetter && $0 < "\u{0250}") || " -’'".contains($0) }),
            (1...8).contains(answer.count),
            answer.allSatisfy({ ("\u{3400}"..."\u{9fff}").contains($0) }),
            !["是", "在", "要", "后", "的", "可以", "应该", "这里", "下次"].contains(where: answer.hasPrefix)
        else { return false }
        return true
    }

    static func isCorrection(_ text: String) -> Bool {
        ["订正", "更正", "纠正", "修正", "Correction"].contains(where: text.hasPrefix)
    }

    var safeFallback: Bool {
        if explicit { return true }
        let text = evidence.focus.text
        if ["指的是", "是指", "意为", "表示"].contains(where: text.contains) {
            return cue.count >= 2 && answer.count <= 40 && !answer.contains("，")
        }
        return cue.count <= 42 && !cue.contains(where: { ("\u{3400}"..."\u{9fff}").contains($0) })
            && answer.count <= 12 && !answer.contains("，") && !answer.contains("的意思")
    }

    /// High-confidence literal notation can fill a model omission. A prose line that merely
    /// switches scripts can also match the old heuristic, so do not force those matches.
    var explicit: Bool {
        let line = evidence.focus.text
        if evidence.note != nil || cue.contains("＿＿＿") { return true }
        guard !cue.contains("，"), !cue.contains(", "), !answer.contains("，"),
            !answer.contains("。") || answer.last == "。" else { return false }
        return ["=", "＝", "⇒", "→", " — ", " means "].contains(where: line.contains)
            || (cue.count <= 40 && answer.count <= 45 && ["：", ":"].contains(where: line.contains))
    }
}
