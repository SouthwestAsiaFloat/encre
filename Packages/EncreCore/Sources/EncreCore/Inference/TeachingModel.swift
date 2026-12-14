import Foundation

extension IncrementalModel {
    public typealias Respond = @Sendable (TeachingTurn) async throws -> String

    /// Optional on-device feedback. No authorization or network fallback is implied.
    public static func checkAnswer(
        _ answer: String, for item: StudyQuestion, onDevice: Respond
    ) async throws -> AnswerFeedback {
        guard item.source.isCurrent, let exercise = item.exercise, exercise.kind != .choice else {
            throw StudyError.outdated
        }
        let turn = try TeachingTurn.feedback(question: item.question, solution: item.answer, answer: answer)
        return try await TeachingTurn.feedback(from: onDevice(turn), answer: answer)
            .checked(question: item.question, solution: item.answer, answer: answer)
    }

    /// The agent checks the saved revision and the physical citations between the
    /// two calls. Only the second stage can populate a learner-facing explanation.
    public static func teaching(
        available: @escaping @Sendable () -> Bool, understandChapters: Bool = false, respond: @escaping Respond
    ) -> Self {
        var result = Self(available: available) { request in
            try await TeachingTurn.proposals(from: respond(.draft(request)))
        }
        result.useChapterContext = true
        if understandChapters { result.interpret = respond }
        result.review = { request, proposals in
            let reply = try await respond(.audit(request, proposals))
            return try TeachingTurn.approved(proposals, from: reply)
        }
        return result
    }
}

/// One closed calculation. The audit gets the requested unit, never the
/// author's number. Keep compound units opaque and case-sensitive. A range,
/// derivation, ratio or multi-part solution stays in the open review path.
struct CalculationResult: Equatable {
    let number: Decimal
    let unit: String

    init?(_ text: String) {
        let input = text.trimmingCharacters(in: .whitespaces)
        guard input.count <= 48,
              let head = input.range(of: #"^[+−-]?[0-9]{1,16}(?:\.[0-9]{1,16})?"#, options: .regularExpression),
              let value = Decimal(string: input[head].replacingOccurrences(of: "−", with: "-"),
                                  locale: Locale(identifier: "en_US_POSIX"))
        else { return nil }
        let suffix = String(input[head.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard suffix.isEmpty || suffix.range(
            of: #"^(?:%|[°℃℉\p{L}][\p{L}°℃℉²³·/()]{0,15})$"#, options: .regularExpression
        ) != nil else { return nil }
        number = value
        unit = suffix
    }

    func agrees(with other: Self) -> Bool {
        if unit == other.unit { return number == other.number }
        if unit == "%", other.unit.isEmpty { return number == other.number * 100 }
        if unit.isEmpty, other.unit == "%" { return number * 100 == other.number }
        return false
    }

    /// Some solvers put the unit in the derivation only. In that case insist
    /// on the same signed value in pick AND an explicit matching quantity in
    /// the derivation. Never infer a scale or unit from the chapter or question.
    func verified(by pick: String, explanation: String) -> Bool {
        guard let response = Self(pick.folding(options: .widthInsensitive, locale: nil)) else { return false }
        if agrees(with: response) { return true }
        guard response.unit.isEmpty, !unit.isEmpty, unit != "%", response.number == number else { return false }
        let why = explanation.folding(options: .widthInsensitive, locale: nil)
        let pattern = #"(?<![\d.+−-])[+−-]?\d+(?:\.\d+)?\s*"# + NSRegularExpression.escapedPattern(for: unit)
            + #"(?![\d/·²³\p{Latin}\p{Greek}])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        return regex.matches(in: why, range: NSRange(why.startIndex..., in: why)).contains { result in
            guard let range = Range(result.range, in: why) else { return false }
            return Self(String(why[range])) == self
        }
    }
}

extension Exercise {
    var calculation: CalculationResult? { kind == .apply ? CalculationResult(solution) : nil }
}

extension TeachingTurn {
    /// One malformed item must not invalidate a sibling. Never decode a vendor
    /// response directly into a trusted NoteFact or an already reviewed Exercise.
    private struct Item<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }
    private struct Draft: Decodable {
        let source, support: Int
        let cue, anchor, prompt, solution: String
        let kind: Exercise.Kind
        let wrong: [String]
    }
    private struct Proposals: Decodable { let cards: [Item<Draft>] }
    private struct Review: Decodable {
        let id: Int
        let supported, pass: Bool
        let pick: String?
        let why: String
    }
    private struct Audit: Decodable { let checks: [Item<Review>] }

    static func proposals(from text: String) throws -> [LessonPoint] {
        let drafts = try JSONDecoder().decode(Proposals.self, from: Data(text.utf8))
        func trim(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        return drafts.cards.prefix(6).compactMap { item in
            guard let d = item.value else { return nil }
            let prompt = trim(d.prompt).replacingOccurrences(of: #"[_＿]{2,}"#, with: "＿＿＿", options: .regularExpression)
            let kind: Exercise.Kind = prompt.contains("＿＿＿") && d.kind != .choice ? .cloze : d.kind
            let exercise = Exercise(kind: kind, solution: trim(d.solution),
                                    wrong: kind == .choice ? d.wrong.map(trim) : [], explanation: "")
            guard exercise.valid(for: prompt) else { return nil }
            var point = LessonPoint(source: d.source, support: d.support, cue: trim(d.cue),
                                    answer: trim(d.anchor), question: prompt)
            point.exercise = exercise
            return point
        }
    }

    // A positive JSON flag occasionally accompanies an explicit veto in the
    // explanation. Drop that card before publishing or trimming any text.
    // "pick" and "proposed" can also be words in a language lesson.
    private static func canShowExplanation(_ text: String) -> Bool {
        guard Exercise.safe(text, limit: 200) else { return false }
        let auditFields = #"(?i)(?<![a-z])(?:proposed\s*(?:答案|回答|作答|译|answer\b)|pick\s*(?:留空|为空|字段))"#
        let veto = #"(?:无法独立作答|(?:^|[，。；,.!?！？]\s*)(?:因此|所以|故)?(?:该|此|本题的?)?(?:作答|回答|答案)(?:错误|有误|不正确|不成立))"#
        return text.range(of: auditFields, options: .regularExpression) == nil
            && text.range(of: veto, options: .regularExpression) == nil
    }

    static func approved(_ points: [LessonPoint], from text: String) throws -> [LessonPoint] {
        let result = try JSONDecoder().decode(Audit.self, from: Data(text.utf8))
        let decisions = Dictionary(grouping: result.checks.compactMap(\.value), by: \.id)
        return points.enumerated().compactMap { i, draft in
            guard var ex = draft.exercise, let rows = decisions[i + 1], rows.count == 1,
                let check = rows.first, check.supported, check.pass, canShowExplanation(check.why)
            else { return nil }
            if let expected = ex.calculation {
                guard let pick = check.pick, expected.verified(by: pick, explanation: check.why) else { return nil }
            } else if ex.solveIndependently {
                guard let pick = check.pick else { return nil }
                let value = pick.trimmingCharacters(in: .whitespacesAndNewlines)
                if ex.kind == .choice {
                    guard value == ex.solution else { return nil }
                } else {
                    let pick = NoteFact.normalize(value)
                    let expected = NoteFact.normalize(ex.solution)
                    // Sentence-initial capitals in a note are not an answer
                    // disagreement for a single lexical item. Keep symbols and
                    // case-sensitive gaps exact.
                    let lexical = ex.kind != .cloze && expected.count >= 3
                        && expected.dropFirst() == expected.dropFirst().lowercased()
                        && pick.dropFirst() == expected.dropFirst()
                        && !["大小写", "大写", "小写"].contains(where: draft.question.contains)
                    guard pick == expected || (lexical && pick.lowercased() == expected.lowercased()) else { return nil }
                }
            }
            var why = check.why
            if ex.kind == .choice {
                // Options are shuffled. Never show a model's positional answer key.
                let letters = #"(?i)(?:故选|应选|选项|答案(?:是|为)|正确的是|option |choice )\s*[A-D](?![a-z])|第[一二三四1-4](?:个?选项|项(?=是|为|正确|错误|准确|符合))|[（(][A-D][)）]"#
                if let label = why.range(of: letters, options: .regularExpression) {
                    let prefix = why[..<label.lowerBound].trimmingCharacters(
                        in: .whitespaces.union(CharacterSet(charactersIn: "，,。；;")))
                    guard prefix.count >= 8, prefix.range(of: letters, options: .regularExpression) == nil
                    else { return nil }
                    why = prefix + "。"
                }
            }
            ex.explanation = why
            var reviewed = draft
            reviewed.exercise = ex
            return reviewed
        }
    }

    var schema: [String: Any] {
        typealias Field = [String: Any]
        let string = ["type": "string"]
        let integer = ["type": "integer"]
        func object(_ fields: [String: Field]) -> Field {
            ["type": "object", "properties": fields, "required": fields.keys.sorted()]
        }
        func collection(_ name: String, _ fields: [String: Field]) -> Field {
            object([name: ["type": "array", "maxItems": 6, "items": object(fields)]])
        }
        switch purpose {
        case .inventory, .inspect, .compose, .verify, .evidenceCheck, .survey, .readInk, .solve, .compareSolution: return collectionSchema
        case .chapters:
            return collection("pages", [
                "link": ["type": "string", "enum": ["start", "same", "unsure", "mixed"]],
                "title": string, "scope": string, "cite": string,
            ])
        case .draft:
            return collection("cards", [
                "source": integer, "support": integer, "cue": string, "anchor": string,
                "kind": ["type": "string", "enum": Exercise.Kind.allCases.map(\.rawValue)],
                "prompt": string, "solution": string,
                "wrong": ["type": "array", "maxItems": 3, "items": string],
            ])
        case .audit:
            return collection("checks", [
                "id": integer, "supported": ["type": "boolean"], "pass": ["type": "boolean"], "pick": string, "why": string,
            ])
        case .feedback:
            return object([
                "observed": string,
                "verdict": ["type": "string", "enum": AnswerFeedback.Verdict.allCases.map(\.rawValue)],
                "comment": string,
            ])
        }
    }
}
