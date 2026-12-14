import Foundation

/// What a student has to supply. This is private marking material and cannot
/// be used to construct the public solver's input.
public struct StudyDemand: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case produce, explain, apply, distinguish
        public var label: String {
            switch self {
            case .produce: "主动写出"
            case .explain: "解释关系"
            case .apply: "推导或计算"
            case .distinguish: "辨析"
            }
        }
    }
    public let mode: Mode
    public let required: [String]
    public let condition: String

    var identity: String {
        ([mode.rawValue, condition] + required.sorted()).map(NoteFact.normalize).joined(separator:"\u{1f}")
    }

    func valid(in sources: [String]) -> Bool {
        guard (1...4).contains(required.count),
              condition.isEmpty || Exercise.safe(condition, limit:100),
              required.allSatisfy({ Exercise.safe($0, limit:140) }),
              Set(required.map(NoteFact.normalize)).count == required.count else { return false }
        if mode != .produce { return true }
        let text = sources.map(Self.canonical).joined(separator:" ")
        return required.allSatisfy { Self.contains($0, in:text) }
    }

    private static func canonical(_ text: String) -> String {
        Exercise.fold(text).replacingOccurrences(of: #"[\s，。！？、,;；:：?!.«»“”\"]+"#,
                                                with:" ", options:.regularExpression)
            .trimmingCharacters(in:.whitespaces)
    }

    /// Preserve accents, signs and word boundaries, including in multi-part answers.
    static func contains(_ phrase: String, in text: String) -> Bool {
        let term = canonical(phrase)
        guard let first = term.first, let last = term.last else { return false }
        func word(_ c: Character) -> Bool { c.isNumber || (c.isLetter && c < "\u{2E80}") }
        let boundary = #"[\p{Latin}\p{Greek}\p{Cyrillic}\p{N}]"#
        let pattern = (word(first) ? "(?<!"+boundary+")" : "") + NSRegularExpression.escapedPattern(for:term)
            + (word(last) ? "(?!"+boundary+")" : "")
        return canonical(text).range(of:pattern,options:.regularExpression) != nil
    }

    func fits(_ card: Practice) -> Bool {
        if mode == .produce {
            guard card.kind != .choice, card.kind != .cloze else { return false }
            return required.allSatisfy { Self.contains($0,in:card.solution) && !Self.contains($0,in:card.prompt) }
        }
        if mode == .apply && card.kind == .choice { return false }
        return !required.contains { Self.contains($0,in:card.prompt) && canonicalLength($0) > 2 }
    }

    private func canonicalLength(_ text: String) -> Int {
        Self.canonical(text).filter { $0.isLetter || $0.isNumber }.count
    }
}

/// For every required component the auditor must point to an actual part
/// of both answers. Explanation text and the solver's basis do not count.
struct AnswerWitness: Decodable {
    let target: Int
    let response, independent: [String]
    let condition: String
    let necessary: Bool

    // When one continuous quote is used for more than one component,
    // require a different textual anchor for each. The semantic verdict
    // is still required. Shared topic words alone cannot prove two clauses.
    private static func distinctSupport(_ terms: [String], in answer: String) -> Bool {
        func anchors(_ s: String) -> Set<String> {
            let words = Exercise.fold(s).split { !$0.isLetter && !$0.isNumber }
            return Set(words.flatMap { word -> [String] in
                if word.count == 1 { return word.first?.isNumber == true ? [String(word)] : [] }
                if word.allSatisfy(\.isASCII) { return [String(word)] }
                return zip(word,word.dropFirst()).map { String([$0.0,$0.1]) }
            })
        }
        let groups = terms.map(anchors)
        let evidence = anchors(answer)
        return groups.indices.allSatisfy { i in
            let others = groups.indices.filter { $0 != i }.reduce(into:Set<String>()) { $0.formUnion(groups[$1]) }
            return !groups[i].subtracting(others).isDisjoint(with:evidence)
        }
    }

    static func complete(_ rows: [Self]?, for goals: [Objective], card: Practice,
                         attempt: IndependentSolution) -> Bool {
        guard !goals.isEmpty, let supplied = rows, Set(supplied.map(\.target)) == Set(goals.map(\.id)),
              supplied.allSatisfy(\.necessary) else { return false }
        // Accept one witness per component as well as one per objective, only
        // with a single consistent condition and exactly the expected arity.
        var combined = [Self]()
        for goal in goals {
            let parts = supplied.filter { $0.target == goal.id }
            guard let first = parts.first else { return false }
            if parts.count == 1 { combined.append(first); continue }
            guard parts.count == goal.point.demand?.required.count,
                  parts.allSatisfy({ $0.condition == first.condition && $0.response.count == 1 && $0.independent.count == 1 })
            else { return false }
            combined.append(Self(target:first.target,response:parts.flatMap(\.response),
                                 independent:parts.flatMap(\.independent),condition:first.condition,necessary:true))
        }
        let rows: [Self]? = combined
        // Exact spans can be checked directly even if the reviewer paraphrases
        // its quotes. An explicit veto is never overridden.
        if goals.allSatisfy({ goal in
            guard let d = goal.point.demand, d.mode == .produce, d.fits(card),
                  let row = rows?.first(where:{ $0.target == goal.id }),row.necessary,
                  rows?.count == goals.count,
                  d.condition.isEmpty || StudyDemand.contains(d.condition,in:card.prompt) || (Exercise.safe(row.condition,limit:180)
                    && StudyDemand.contains(row.condition,in:card.prompt)) else { return false }
            return d.required.allSatisfy { StudyDemand.contains($0,in:attempt.answer) }
        }) { return true }
        guard let rows, rows.count == goals.count else { return false }
        for goal in goals {
            guard let demand = goal.point.demand,
                  let row = rows.first(where: { $0.target == goal.id }), row.necessary,
                  demand.condition.isEmpty || StudyDemand.contains(demand.condition,in:card.prompt) || (Exercise.safe(row.condition,limit:180)
                    && StudyDemand.contains(row.condition,in:card.prompt)) else { return false }
            // A single quotation may cover all components of the same definition.
            // Expand only when every required span is literally present in the
            // quoted response. Never accept just one component as proof of all.
            var response = row.response
            var independent = row.independent
            if independent.count == 1, demand.required.count > 1,
               demand.mode != .produce, demand.mode != .apply,
               StudyDemand.contains(attempt.answer,in:independent[0]),
               demand.required.allSatisfy({ !StudyDemand.contains($0,in:card.prompt) }) {
                let components = demand.required
                if response.count == 1 && components.allSatisfy({ StudyDemand.contains($0,in:response[0]) }) {
                    response = components
                }
                // One continuous independent answer can be cited for several
                // clauses if the marked solution has each exact required span.
                if response.count == components.count,
                   zip(components,response).allSatisfy({ StudyDemand.contains($0.0,in:$0.1) }),
                   distinctSupport(components, in:attempt.answer) {
                    independent = Array(repeating:independent[0],count:components.count)
                }
            }
            guard response.count == demand.required.count, independent.count == demand.required.count else { return false }
            for (i, span) in response.enumerated() {
                let other = independent[i]
                guard Exercise.safe(span,limit:240), Exercise.safe(other,limit:240),
                      StudyDemand.contains(span,in:card.solution), StudyDemand.contains(other,in:attempt.answer)
                else { return false }
                if demand.mode == .produce {
                    guard StudyDemand.contains(demand.required[i],in:span),
                          StudyDemand.contains(demand.required[i],in:other) else { return false }
                }
                if card.kind != .choice && !(demand.mode == .apply && card.kind == .apply),
                   StudyDemand.contains(span,in:card.prompt) { return false }
            }
        }
        return true
    }
}

extension Concept {
    var identity: String { Self.key(claim,demand) }

    func repeatsProduction(_ other: Self) -> Bool {
        guard let a = demand, let b = other.demand, a.mode == .produce, b.mode == .produce,
              Set(refs) == Set(other.refs),
              Set(a.required.map(NoteFact.normalize)) == Set(b.required.map(NoteFact.normalize))
        else { return false }
        if a.condition.isEmpty || b.condition.isEmpty { return relation != nil || other.relation != nil }
        return StudyDemand.contains(a.condition,in:b.condition) || StudyDemand.contains(b.condition,in:a.condition)
    }
    static func key(_ claim: String, _ demand: StudyDemand?) -> String {
        NoteFact.normalize(claim) + (demand.map { "\u{1e}" + $0.identity } ?? "")
    }
}

/// A two-sided, extractive relation. Both sides must be present in the
/// cited passages. The instruction is public and distinct from the goal.
struct RecallRelation: Codable, Sendable {
    let refs: [Int]
    let cue, answer, instruction: String
    struct Anchor: Codable, Sendable {
        let id: Int
        let quote: String
    }
    // Ordered extracts tied to individual sources. The composed cue is
    // constructed locally, never accepted as a verbatim quotation.
    var anchors: [Anchor]?
    var value: Int?

    func witnessed(in lines: [StudyLine]) -> Bool {
        if anchors == nil && value == nil { return grounded(lines.map(\.text)) }
        guard let anchors, let value, (2...5).contains(anchors.count),
              Set(refs) == Set(anchors.map(\.id) + [value]), Set(refs).count >= 2,
              cue == anchors.map(\.quote).joined(separator:" · "),
              let row = lines.first(where:{ $0.id == value }), !row.context,
              NoteFact.normalize(row.text).contains(NoteFact.normalize(answer)),
              StudyDemand.contains(answer,in:row.text) else { return false }
        return anchors.allSatisfy { anchor in
            guard let line = lines.first(where:{ $0.id == anchor.id }),
                  Exercise.safe(anchor.quote,limit:60) else { return false }
            return NoteFact.normalize(line.text).contains(NoteFact.normalize(anchor.quote))
                && StudyDemand.contains(anchor.quote,in:line.text)
        }
    }

    func remapped(_ ids: [Int:Int]) -> Self? {
        guard refs.allSatisfy({ ids[$0] != nil }) else { return nil }
        return Self(refs:refs.compactMap { ids[$0] },cue:cue,answer:answer,instruction:instruction,
                    anchors:anchors?.compactMap { a in ids[a.id].map { Anchor(id:$0,quote:a.quote) } },
                    value:value.flatMap { ids[$0] })
    }

    var point: Concept? {
        guard Exercise.safe(cue,limit:80), Exercise.safe(answer,limit:100),
              Exercise.safe(instruction,limit:80), !StudyDemand.contains(answer,in:cue),
              !StudyDemand.contains(answer,in:instruction) else { return nil }
        let demand = StudyDemand(mode:.produce,required:[answer],condition:cue)
        return Concept(refs:refs,kind:"fact",claim:cue + " → " + answer,
                       goal:"根据提示主动写出完整表达",demand:demand,relation:self)
    }

    func grounded(_ sources: [String]) -> Bool {
        guard anchors == nil, value == nil, sources.contains(where:{ StudyDemand.contains(cue,in:$0) }),
              sources.contains(where:{ StudyDemand.contains(answer,in:$0) }) else { return false }
        return sources.allSatisfy { StudyDemand.contains(cue,in:$0) || StudyDemand.contains(answer,in:$0) }
    }

    // Only factor out a single delimited cue. Never guess where a word
    // inside the instruction begins or silently remove a qualification.
    private var slot: [String] {
        for (l,r) in [("“","”"),("「","」"),("‘","’"),("\"","\""),("«","»")] {
            let parts = instruction.components(separatedBy:l + cue + r)
            if parts.count == 2 { return [parts[0] + l, r + parts[1]] }
        }
        return [instruction]
    }

    // A single operation over a list of arguments, never a bundle of
    // sibling questions. Split whenever one argument hints at another.
    static func exercises(_ goals: [Objective]) -> [Practice] {
        var cards = [Practice]()
        var group = [(Int,Self)]()
        func emit() {
            guard let first = group.first else { return }
            let slot = first.1.slot
            let cues = group.map { $0.1.cue }.joined(separator:" ｜ ")
            let prompt = slot.count == 2 ? slot[0] + cues + slot[1]
                : first.1.instruction.contains(first.1.cue) && group.count == 1
                    ? first.1.instruction : first.1.instruction + "　" + cues
            let includeKey = group.contains { _,item in
                item.anchors?.contains { anchor in
                    anchor.id == item.value && item.answer.hasPrefix(anchor.quote + " ")
                } == true
            }
            let format = includeKey ? "每项都要写出完整短语，包含开头给定的词，按提示顺序逐项回答。" : ""
            cards.append(Practice(targets: group.map { $0.0 },kind:.recall,prompt:format + prompt,
                                  solution:group.map { $0.1.answer }.joined(separator:"；"),wrong:[]))
            group.removeAll()
        }
        for goal in goals {
            guard let entry = goal.point.relation else { continue }
            if group.count == 3 || group.contains(where: { item in
                (entry.anchors == nil) != (item.1.anchors == nil) || entry.slot != item.1.slot ||
                StudyDemand.contains(item.1.answer,in:entry.cue) || StudyDemand.contains(entry.answer,in:item.1.cue) ||
                StudyDemand.contains(item.1.answer,in:entry.answer) || StudyDemand.contains(entry.answer,in:item.1.answer) ||
                StudyDemand.contains(entry.cue,in:item.1.cue) || StudyDemand.contains(item.1.cue,in:entry.cue)
            }) { emit() }
            group.append((goal.id,entry))
        }
        emit()
        return cards
    }
}
