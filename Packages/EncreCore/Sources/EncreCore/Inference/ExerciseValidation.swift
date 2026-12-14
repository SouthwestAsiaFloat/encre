import Foundation

extension NoteFact {
    /// A comparison may join two premises using the second subject as its
    /// anchor. That subject is not an alternative definition of the first one.
    /// Prefer a separately reviewed question on the same physical statement
    /// when the pair would otherwise suppress both. Never break a real tie.
    static func resolvingOverlappingPractice(_ facts: [Self]) -> [Self] {
        guard facts.contains(where: { $0.exercise?.kind == .compare && $0.evidence.note != nil }) else { return facts }
        let single = Dictionary(grouping: facts.filter {
            guard let task = $0.exercise, task.solveIndependently, $0.evidence.note == nil, !$0.correction
            else { return false }
            return LessonBatch.containsAnswer(Exercise.fold(task.solution), in: Exercise.fold($0.answer))
        }, by: \.topic)
        guard !single.isEmpty else { return facts }
        return facts.filter { pair in
            guard pair.exercise?.kind == .compare, !pair.correction,
                  let linked = pair.evidence.note, let matches = single[pair.topic]
            else { return true }
            let focus = normalize(pair.evidence.focus.text)
            let second = normalize(linked.text)
            let has = LessonBatch.containsAnswer
            let link = normalize(pair.answer)
            guard has(pair.topic, focus), !has(pair.topic, second),
                has(link, second), !has(link, focus), !isCorrection(second) else { return true }
            return !matches.contains {
                $0.evidence.focus == pair.evidence.focus && has(normalize($0.answer), focus)
                    && !has(normalize($0.answer), second)
            }
        }
    }
}

extension Exercise {
    static func fold(_ text: String) -> String {
        NoteFact.normalize(text).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "«»“”\"，,。.!！?？ "))
    }

    static func safe(_ text: String, limit: Int) -> Bool {
        (1...limit).contains(text.count) && text.utf8.count <= 4 * limit
            && !LessonBatch.unsafe(text) && !text.contains(where: \.isNewline)
            && text.contains(where: { $0.isLetter || $0.isNumber })
            && !text.unicodeScalars.contains { $0.properties.isDefaultIgnorableCodePoint || $0.value < 32 }
    }

    /// Closed responses have a useful independent agreement check. A translation
    /// or open explanation instead needs an assessment of the proposed wording.
    var solveIndependently: Bool {
        if kind == .choice || kind == .cloze { return true }
        let term = Self.fold(solution)
        return (kind == .apply || kind == .recall) && term.count <= 24
            && !term.isEmpty && term.allSatisfy { $0.isLetter && $0 < "\u{0250}" }
    }

    /// A measured quantity or an element of a data set can equal the result.
    /// Only allow that overlap in a calculation, still subject to the independent audit.
    private func repeatsInputValue(_ question: String) -> Bool {
        guard kind == .apply, solution.range(
            of: #"^[+−-]?[0-9]+(?:[.,][0-9]+)?(?:\s*[%°℃Ω\p{L}²³]{1,6})?$"#, options: .regularExpression
        ) != nil, question.range(
            of: #"(?i)答案|结果(?:为|是)|得数|正确值|answer|solution|result\s*(?:is|=)"#, options: .regularExpression
        ) == nil else { return false }
        return question.range(
            of: #"(?i)[?？]|求|计算|算出|\b(?:calculate|compute|find|calculez)\b"#, options: .regularExpression
        ) != nil
    }

    // Paired underscores within an identifier are meaningful, not a fill-in blank.
    private static func containsBlank(_ text: String) -> Bool {
        let visible = text.replacingOccurrences(of: #"__[\p{L}][\p{L}\d_]*?__"#, with: "", options: .regularExpression)
        return visible.contains("__") || visible.contains("＿＿")
    }

    func valid(for question: String) -> Bool {
        guard Self.safe(question, limit: 260), LessonQuality.meaningfulPrompt(question),
            !question.contains("【"), !question.contains("】"),
            Self.safe(solution, limit: 240),
            !NoteFact.leaks(Self.fold(question), answer: Self.fold(solution)) || repeatsInputValue(question),
            !Self.containsBlank(solution),
            explanation.isEmpty || Self.safe(explanation, limit: 200)
        else { return false }
        let gap = Self.containsBlank(question)
        if kind == .cloze { guard LessonBatch.cloze(question) != nil else { return false } }
        if kind != .choice { return wrong.isEmpty && (kind == .cloze || !gap) }
        if gap && LessonBatch.cloze(question) == nil { return false }
        guard (1...3).contains(wrong.count), Set(choices.map(Self.fold)).count == choices.count else { return false }
        return choices.allSatisfy {
            Self.safe($0, limit: 120) && !$0.contains("__") && !$0.contains("＿＿")
                && $0.range(of: #"^\s*(?:[A-Da-d][.．、:：)]|[（(][A-Da-d][）)])\s*"#,
                            options: .regularExpression) == nil
                && !["以上都", "以上皆", "all of the above", "none of the above", "正确答案", "✅", "❌"]
                    .contains(where: $0.lowercased().contains)
        }
    }
}

extension LessonBatch {
    /// A missing second ID is recoverable only when exactly one adjacent line
    /// supplies the missing quote. The reviewer must see the resolved citations too.
    func candidate(_ point: LessonPoint) -> LessonPoint? {
        if anchoredExercise(point) != nil {
            guard point.support == 0, let exercise = point.exercise else { return point }
            let tail = sources[point.source - 1]
            let heads = sources.indices.filter {
                Self.continues(sources[$0], with: tail, question: point.question, solution: exercise.solution)
            }
            guard let head = heads.first else { return point }
            guard heads.count == 1 else { return nil }
            var linked = LessonPoint(source: point.source, support: head + 1, cue: point.cue,
                                     answer: point.answer, question: point.question)
            linked.exercise = exercise
            return anchoredExercise(linked) == nil ? nil : linked
        }
        guard point.support == 0, point.source > 0, point.source <= sources.count else { return nil }
        let source = sources[point.source - 1].evidence
        guard source.note == nil,
            Self.hasQuote(source.focus.text, point.cue) != Self.hasQuote(source.focus.text, point.answer)
        else { return nil }
        let candidates = sources.indices.compactMap { i -> LessonPoint? in
            guard i + 1 != point.source else { return nil }
            var joined = LessonPoint(source: point.source, support: i + 1, cue: point.cue,
                                     answer: point.answer, question: point.question)
            joined.exercise = point.exercise
            return anchoredExercise(joined) == nil ? nil : joined
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    /// A model may quote two phrases from a continuation while borrowing its
    /// subject from an unfinished line above. Bind both before review so either
    /// edit invalidates the exercise. Do not attach a heading by proximity alone.
    private static func continues(
        _ head: StudyInput, with tail: StudyInput, question: String, solution: String
    ) -> Bool {
        let a = head.evidence.focus, b = tail.evidence.focus
        guard head.evidence.note == nil, tail.evidence.note == nil,
              a.text.trimmingCharacters(in: .whitespaces).last.map({ "，,：:".contains($0) }) == true,
              a.region.midY + a.region.height * 0.5 < b.region.midY,
              abs(a.region.x - b.region.x) <= 0.14, let distance = distance(head, tail), distance < 0.105
        else { return false }
        let visible = Exercise.fold(question + " " + solution)
        let rest = Exercise.fold(b.text)
        let chars = Array(Exercise.fold(a.text))
        for i in chars.indices where i + 1 < chars.count {
            let pair = chars[i...i+1]
            if pair.allSatisfy({ ("\u{3400}"..."\u{9fff}").contains($0) }),
               visible.contains(String(pair)), !rest.contains(String(pair)) { return true }
        }
        return Exercise.fold(a.text).split { !$0.isLetter || $0 > "\u{024F}" }.contains { token in
            let term = String(token)
            return term.count >= 4 && containsAnswer(term, in: visible) && !containsAnswer(term, in: rest)
        }
    }

    private static func hasQuote(_ text: String, _ term: String) -> Bool {
        let quote = NoteFact.normalize(term)
        let line = NoteFact.normalize(text)
        guard !quote.isEmpty else { return false }
        if containsAnswer(quote, in: line) { return true }
        // Transcription and generation often space the boundary between Chinese
        // and digits differently. Keep word boundaries, signs and decimal places.
        guard line.contains(" ") || quote.contains(" ") else { return false }
        func joined(_ value: String) -> String {
            value.replacingOccurrences(
                of: #"(?<=\p{Han}) (?=\p{N})|(?<=\p{N}) (?=\p{Han})"#, with: "", options: .regularExpression)
        }
        return containsAnswer(joined(quote), in: joined(line))
    }

    /// Both a question in the target language and its translation can end
    /// in a question mark. Require an actual pair, not a lone unanswered question.
    private static func bilingualQuestion(_ point: LessonPoint, in text: String) -> Bool {
        guard point.exercise?.kind == .translate,
            text.filter({ "?？".contains($0) }).count == 2 else { return false }
        let parts = text.split { "?？".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, !parts.contains(""),
              parts.filter({ $0.range(of: #"\p{Han}"#, options: .regularExpression) != nil }).count == 1,
              parts.filter({ $0.range(of: #"\p{Latin}"#, options: .regularExpression) != nil }).count == 1
        else { return false }
        func bare(_ value: String) -> String { value.trimmingCharacters(in: CharacterSet(charactersIn: "?？ ")) }
        return Set(parts) == Set([bare(point.cue), bare(point.answer)])
    }

    /// A correction must be supported by positive evidence. An elided form
    /// can occur as a prefix in the answer and as a standalone example in the note.
    private static func suppliesElision(_ material: [String], solution: String, prompt: String) -> Bool {
        let source = NoteFact.normalize(material.joined(separator: " ")).lowercased()
        let question = NoteFact.normalize(prompt).lowercased()
        let result = NoteFact.normalize(solution).lowercased()
        return source.split(whereSeparator: { !$0.isLetter && $0 != "'" }).contains { term in
            term.count >= 2 && term.last == "'" && term.first?.isLetter == true
                && result.contains(term) && !question.contains(term)
        }
    }

    /// Preserve the relation in a continuous quote when a broad subject
    /// has different properties (for instance, where a process occurs and what it produces).
    /// A bare definition or an explicit pair retains its ordinary conflict key.
    private static func subject(_ cue: String, anchor: String, in text: String) -> String {
        guard let start = text.range(of: cue), let end = text.range(of: anchor),
              start.upperBound < end.lowerBound else { return cue }
        let link = String(text[start.upperBound..<end.lowerBound])
        guard link.range(of: #"^\p{Han}{2,8}[在于向从至]$"#, options: .regularExpression) != nil,
              !link.contains("不"), !link.contains("等于") else { return cue }
        return cue + link
    }

    /// In short bilingual notes the model may include a connecting word in
    /// one quotation and omit it in a repeat. Use the literal definition in
    /// the same clause, without matching across punctuation or changing tense.
    private static func gloss(_ cue: String, anchor: String, in text: String) -> String {
        guard cue.range(of: #"^\p{Latin}+$"#, options: .regularExpression) != nil,
              anchor.range(of: #"^\p{Han}{2,10}$"#, options: .regularExpression) != nil
        else { return anchor }
        let parts = text.split { "，,。.;；".contains($0) }
        let clauses = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter {
            $0.hasPrefix(cue + " ") && $0.hasSuffix(anchor)
        }
        guard clauses.count == 1, let clause = clauses.first else { return anchor }
        let tail = String(clause.dropFirst(cue.count)).trimmingCharacters(in: .whitespaces)
        let connector = String(tail.dropLast(anchor.count))
        guard ["说", "指", "表", "表示", "是", "接", "后接", "后面放", "用于", "代表"].contains(connector) else {
            return anchor
        }
        return tail
    }

    /// For a comparison, a second citation may be independently attested by a
    /// concept in the question and a separate attribute in the solution. Neither
    /// shared words nor a phrase from a distractor can justify another citation.
    private static func supportsComparison(
        _ other: String, against main: String, prompt: String, solution: String
    ) -> Bool {
        func terms(_ text: String, length: Int) -> [String] {
            let chars = Array(text)
            guard chars.count >= length else { return [] }
            return (0...(chars.count - length)).compactMap { i in
                let word = chars[i..<(i + length)]
                guard word.allSatisfy({ $0.isLetter && $0 >= "\u{3400}" && $0 <= "\u{9fff}" })
                else { return nil }
                let term = String(word)
                return other.contains(term) && !main.contains(term) ? term : nil
            }
        }
        let heads = terms(prompt, length: 2)
        guard !heads.isEmpty else { return false }
        return terms(solution, length: 4).contains { tail in
            !prompt.contains(tail) && heads.contains { head in
                solution.contains(head) && !tail.contains(head)
            }
        }
    }

    /// Prove the knowledge relation, independently of how the learner is asked to use it.
    /// Only adjacent, contributing lines may be joined. One must belong to the saved delta.
    func anchoredExercise(_ point: LessonPoint) -> NoteFact? {
        let n = request.changed.count
        guard let exercise = point.exercise, exercise.valid(for: point.question),
            point.source > 0, point.source <= sources.count, (0...sources.count).contains(point.support),
            point.support != point.source, point.source <= n || (1...n).contains(point.support),
            Exercise.safe(point.cue, limit: 100), Exercise.safe(point.answer, limit: 160) else { return nil }
        let primary = sources[point.source - 1]
        var first = primary.evidence.focus
        var second = primary.evidence.note
        let cue = point.cue
        let anchor = point.answer
        let has = Self.hasQuote
        if Exercise.fold(cue) == Exercise.fold(anchor) {
            // The teaching unit of a translation may be the whole utterance.
            guard exercise.kind == .translate, point.support == 0, second == nil,
                Exercise.fold(first.text) == Exercise.fold(cue), cue.split(whereSeparator: \.isWhitespace).count >= 3,
                has(point.question, cue) || has(exercise.solution, cue) else { return nil }
        }
        if point.support == 0 && second == nil {
            let text = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.last.map({ "，,：:…".contains($0) }) == true ||
                text.range(of: #"(?i)\b\p{Latin}+\s+(?:that|because|although|when|que|lorsque|quand)$"#,
                           options: .regularExpression) != nil { return nil }
        }
        func pair(in input: StudyInput) -> NoteFact? {
            NoteFact.extract(input).first { fact in
                fact.explicit && ((has(fact.cue, cue) && has(fact.answer, anchor))
                    || (has(fact.cue, anchor) && has(fact.answer, cue)))
            }
        }

        // Canonicalize explicit pairs even if the model reversed the direction of practice.
        var identity = pair(in: primary)
        if point.support != 0 {
            let other = sources[point.support - 1]
            let line = other.evidence.focus
            guard second == nil, other.evidence.note == nil, Self.distance(primary, other) != nil else { return nil }
            second = line
            let inOrder = has(first.text, cue) && has(line.text, anchor)
            if !inOrder && has(first.text, anchor) && has(line.text, cue) {
                second = first
                first = line
            } else if !inOrder {
                // A contrast may quote both halves of one line. The other must then
                // contribute a verifiable term to the stem or solution, not just a distractor.
                let visible = point.question + " " + exercise.solution
                func visiblePair(_ input: StudyInput) -> NoteFact? {
                    NoteFact.extract(input).first { fact in
                        has(visible, fact.cue) && (fact.explicit ? has(visible, fact.answer) : fact.cue.count > 3)
                    }
                }
                if has(first.text, cue) && has(first.text, anchor) {
                    if let extra = visiblePair(other) {
                        if point.source > n {
                            identity = extra
                            second = first
                            first = line
                        }
                    } else {
                        let comparison = exercise.kind == .compare && Self.supportsComparison(
                            line.text, against: first.text, prompt: point.question, solution: exercise.solution)
                        guard point.source <= n, comparison || Self.continues(
                            other, with: primary, question: point.question, solution: exercise.solution)
                        else { return nil }
                    }
                } else if has(line.text, cue) && has(line.text, anchor), let extra = visiblePair(primary) {
                    if point.support <= n {
                        identity = pair(in: other)
                        second = first
                        first = line
                    } else { identity = extra }
                } else { return nil }
            }
        }

        let spans = [first.text, second?.text].compactMap { $0 }
        // A recall prompt must withhold some of its evidence. Copying every
        // cited line into the stem leaves only outside knowledge to retrieve.
        // Translation, application and correction can legitimately show the input.
        if exercise.kind == .recall {
            let prompt = Exercise.fold(point.question)
            if spans.allSatisfy({ has(prompt, Exercise.fold($0)) }) { return nil }
        }
        guard spans.contains(where: { has($0, cue) }), spans.contains(where: { has($0, anchor) }),
            has(first.text, cue) || has(first.text, anchor) || (point.support > 0 && identity != nil),
            !spans.contains(where: { Self.unsafe($0) || LessonQuality.excluded($0) }),
            !spans.allSatisfy({ $0.hasSuffix("?") || $0.hasSuffix("？") })
                || (second == nil && Self.bilingualQuestion(point, in: first.text)),
            spans.allSatisfy({ LessonQuality.related(cue: cue, answer: anchor, in: $0) })
        else { return nil }
        // A closed question must not silently ask about a different term from a
        // neighbouring line. New names in invented contexts are still allowed.
        if exercise.solveIndependently && exercise.kind != .choice {
            let terms = point.question.lowercased().split { !$0.isLetter || $0 >= "\u{0250}" }
                .filter { $0.count >= 4 }.map(String.init)
            let cited = spans.joined(separator: " ").lowercased()
            let outside = (request.changed + request.nearby)
                .filter { $0.id != point.source && $0.id != point.support }
                .map { $0.text + " " + ($0.margin ?? "") }.joined(separator: " ").lowercased()
            if terms.contains(where: { !has(cited, $0) && has(outside, $0) }) { return nil }
        }
        if let pair = identity, !pair.correction {
            // Never use the writer's own explicit assertion as the erroneous
            // option or as a mistake to fix using only the model's world knowledge.
            let stem = Exercise.fold(point.question)
            let solved = Exercise.fold(exercise.solution)
            let options = Set(exercise.wrong.map(Exercise.fold))
            for (left, right) in [(pair.cue, pair.answer), (pair.answer, pair.cue)] {
                let side = Exercise.fold(right)
                guard has(stem, Exercise.fold(left)), !has(solved, side) else { continue }
                if exercise.kind == .choice && options.contains(side) { return nil }
                if exercise.kind == .correct && has(stem, side) { return nil }
            }
        }
        if exercise.kind == .correct {
            // A distractor invented for practice is fine. Do not "repair" the writer's own
            // assertion from outside knowledge if the source supplies no positive correction.
            let quotedMistake = [cue, anchor].contains { quote in
                has(Exercise.fold(point.question), Exercise.fold(quote))
                    && !has(Exercise.fold(exercise.solution), Exercise.fold(quote))
            }
            if quotedMistake && !spans.contains(where: NoteFact.isCorrection)
                && ![cue, anchor].contains(where: { has(Exercise.fold(exercise.solution), Exercise.fold($0)) })
                && !Self.suppliesElision(spans, solution: exercise.solution, prompt: point.question) {
                return nil
            }
        }
        let proof = Evidence(origin: .handwriting, focus: first, line: [], context: "", note: second)
        let subject = second == nil ? Self.subject(cue, anchor: anchor, in: first.text) : cue
        let gloss = second == nil ? Self.gloss(cue, anchor: anchor, in: first.text) : anchor
        return NoteFact(cue: identity?.cue ?? subject, answer: identity?.answer ?? gloss, evidence: proof,
                        correction: identity?.correction ?? NoteFact.isCorrection(first.text),
                        recall: point.question, exercise: exercise)
    }
}

extension LessonBatch {
    /// If the task and its solution both name two expressions as the subjects
    /// of a contrast, one quoted expression cannot establish the meaning of the
    /// other. Do not apply this to examples invented for practice.
    private static let namedPair: NSRegularExpression? = {
        let word = #"[\p{Latin}]+(?:['-][\p{Latin}]+)*"#
        let phrase = word + "(?: " + word + "){0,4}"
        let join = #"\s*(?:和|与|跟|及|/|、| vs\.? )\s*"#
        return try? NSRegularExpression(pattern: "(" + phrase + ")" + join + "(" + phrase + ")")
    }()

    private static func lacksContrast(_ prompt: String, answer: String, cue: String, material: String) -> Bool {
        guard let pair = namedPair else { return false }
        for match in pair.matches(in: prompt, range: NSRange(prompt.startIndex..., in: prompt)) {
            guard let left = Range(match.range(at: 1), in: prompt), let right = Range(match.range(at: 2), in: prompt)
            else { continue }
            let a = String(prompt[left]), b = String(prompt[right])
            guard a != b, a.count > 1, b.count > 1, a == cue || b == cue,
                  containsAnswer(a, in: answer), containsAnswer(b, in: answer)
            else { continue }
            if containsAnswer(a, in: material) != containsAnswer(b, in: material) { return true }
        }
        return false
    }

    /// Flag a dependency if both the prompt and the solution borrow a distinctive
    /// term from another line. For continuous Han script use a three-character span.
    private static func borrowedTerms(_ outside: String, absentFrom cited: String, in question: String) -> Set<String> {
        var terms = Set<String>()
        let chars = Array(outside)
        for i in chars.indices where i + 2 < chars.count {
            let span = chars[i...i+2]
            guard span.allSatisfy({ ("\u{3400}"..."\u{9fff}").contains($0) }) else { continue }
            let term = String(span)
            if !cited.contains(term), question.contains(term) { terms.insert(term) }
        }
        for token in outside.split(whereSeparator: { !$0.isLetter || $0 > "\u{024F}" }) where token.count >= 4 {
            let term = String(token)
            if !containsAnswer(term, in: cited), containsAnswer(term, in: question) { terms.insert(term) }
        }
        return terms
    }

    /// A reviewer only saw the cited excerpts. Never let a new premise silently
    /// survive its deletion. A comparison may use one additional *frame* locally
    /// when the learner only has to give the original, independently cited answer.
    func publication(_ point: LessonPoint, exercise: Exercise, fact: NoteFact) -> NoteFact? {
        let question = Exercise.fold(point.question)
        if exercise.kind != .choice,
           question.range(of: #"(?i)(?:以下|下列|下述)哪|which of the following"#, options: .regularExpression) != nil,
           !question.contains("或"), !question.contains("、") { return nil }

        guard exercise.kind == .compare else { return fact }
        let evidence = fact.evidence
        let material = Exercise.fold([evidence.focus.text, evidence.note?.text].compactMap { $0 }.joined(separator: " "))
        let answer = Exercise.fold(exercise.solution)
        guard !Self.lacksContrast(question, answer: answer, cue: Exercise.fold(point.cue), material: material)
        else { return nil }
        var frame: Fragment?
        for line in request.changed + request.nearby where line.id != point.source && line.id != point.support {
            let outside = Exercise.fold(line.text + " " + (line.margin ?? ""))
            let terms = Self.borrowedTerms(outside, absentFrom: material, in: question)
            guard terms.contains(where: { Self.containsAnswer($0, in: answer) }) else { continue }

            // The other subject must occur only in the prompt. No second numerical
            // result, ambiguous link or unanswered question.
            let extra = sources[line.id - 1]
            let anchor = Exercise.fold(point.answer)
            guard frame == nil, evidence.note == nil, line.margin == nil,
                Self.distance(extra, sources[point.source - 1]) != nil,
                !Self.unsafe(line.text), !LessonQuality.excluded(line.text),
                !line.text.hasSuffix("?"), !line.text.hasSuffix("？"),
                anchor.count >= 3, Self.containsAnswer(Exercise.fold(point.cue), in: question),
                Self.containsAnswer(anchor, in: answer), !answer.contains(where: \.isNumber),
                terms.contains(where: { !Self.containsAnswer($0, in: answer) })
            else { return nil }
            frame = extra.evidence.focus
        }
        guard let frame else { return fact }
        let proof = Evidence(origin: evidence.origin, focus: evidence.focus, line: evidence.line,
                             context: evidence.context, note: frame)
        return NoteFact(cue: fact.cue, answer: fact.answer, evidence: proof, correction: fact.correction,
                        recall: fact.recall, generator: fact.generator, exercise: fact.exercise)
    }
}
