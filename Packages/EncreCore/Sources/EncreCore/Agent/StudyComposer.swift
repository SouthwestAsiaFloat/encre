import Foundation

extension IncrementalModel {
    public static func collection(available: @escaping @Sendable () -> Bool, respond: @escaping Respond) -> Self {
        var model = Self.teaching(available: available, understandChapters: true, respond: respond)
        model.collectOnly = true
        return model
    }
}

struct StudyResult: Sendable {
    struct Card: Sendable {
        let targets: [Int]
        let prompt: String
        let exercise: Exercise

        private func citations(_ goals: [Objective], _ lines: [StudyLine]) -> [StudyLine] {
            let refs = Set(goals.filter { targets.contains($0.id) }.flatMap(\.point.refs))
            return lines.filter { refs.contains($0.id) }
        }

        func evidence(for goals: [Objective], in lines: [StudyLine]) -> [String] {
            citations(goals,lines).map(\.text)
        }

        // A verified fragment of a merged cell must still contain every
        // constituent the question relies on, not merely one matching word.
        func provesCompounds(_ quotes: [String]?, goals: [Objective], lines: [StudyLine]) -> Bool {
            let relations = goals.filter { targets.contains($0.id) }.compactMap(\.point.relation)
                .filter { $0.anchors != nil }
            guard !relations.isEmpty else { return true }
            let cited = citations(goals,lines)
            guard let quotes, quotes.count == cited.count else { return false }
            let byID = Dictionary(uniqueKeysWithValues:zip(cited.map(\.id),quotes))
            return relations.allSatisfy { relation in
                guard let value = relation.value, let answer = byID[value],
                      StudyDemand.contains(relation.answer,in:answer), let anchors = relation.anchors else { return false }
                return anchors.allSatisfy { StudyDemand.contains($0.quote,in:byID[$0.id] ?? "") }
            }
        }

        // Only VisualAccess supplies boxes, after checking the grant and saved revision.
        // Keep the topology of split passages through the final independent source check.
        // No neighbouring boxes, proposed mapping, model verdict or chapter metadata.
        func layout(for goals: [Objective], in lines: [StudyLine]) -> [[Int]]? {
            guard goals.contains(where:{ targets.contains($0.id) && $0.point.refs.count > 1 }) else { return nil }
            let cited = citations(goals,lines)
            let boxes = cited.compactMap(\.box)
            guard boxes.count > 1, boxes.count == cited.count,
                  Set(cited.map(\.page)).count == 1 else { return nil }
            return boxes
        }
    }
    var points: [Concept]
    var cards: [Card] = []
    var rest: [Int: String] = [:]
    var reasons: [Int: String] = [:]
    private var outstanding = Set<Int>()
    var covered: Set<Int> { Set(cards.flatMap(\.targets)) }

    /// A pile of previously solved answers does not test a new inference.
    /// Keep the unsupported objective pending. Only collapse multi-part,
    /// verbatim responses on exactly the same set of source passages.
    mutating func deferRepeatedCombinations() {
        var accepted = [Card]()
        for card in cards {
            let refs = Set(card.targets.flatMap { points[$0 - 1].refs })
            let parts = card.exercise.solution.split(whereSeparator: \.isPunctuation)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count > 1, Set(parts).count == parts.count,
               parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isWhitespace } }),
               card.targets.allSatisfy({ points[$0 - 1].kind == "infer" }) {
                var linked = Set<Int>()
                let repeated = parts.allSatisfy { answer in
                    guard let earlier = accepted.first(where: {
                        $0.exercise.kind == card.exercise.kind && $0.exercise.solution == answer &&
                        $0.targets.allSatisfy { Set(points[$0 - 1].refs).isSubset(of:refs) }
                    }) else { return false }
                    linked.formUnion(earlier.targets.flatMap { points[$0 - 1].refs })
                    return true
                }
                if repeated && linked == refs { continue }
            }
            accepted.append(card)
        }
        cards = accepted
    }

    func status(_ ref: Int) -> String {
        if outstanding.contains(ref) { return "gap" }
        let required = points.indices.filter { points[$0].refs.contains(ref) }
        if required.isEmpty { return rest[ref] ?? "gap" }
        return required.allSatisfy { covered.contains($0 + 1) } ? "done" : "gap"
    }

    init(_ inventory: Inventory, original: Inventory, in slice: StudySlice, demanding: Bool = false) {
        var known = Set(slice.prior)
        points = []
        if demanding { outstanding.formUnion(inventory.gaps) }
        let oriented = demanding && slice.reading == nil ? RecallRelation.directions(inventory.points,in:slice.lines) : [:]
        for (i, raw) in inventory.points.enumerated() {
            let proposed = oriented[i]?.point ?? raw
            guard i < 40, proposed.supported(in: slice.lines) else {
                if demanding { outstanding.formUnion(proposed.refs) }
                continue
            }
            // A reviewer cannot promote a unanimously non-learning passage just by naming a goal.
            if proposed.refs.allSatisfy(original.skip.contains) {
                outstanding.formUnion(proposed.refs)
                continue
            }
            var point = proposed.linkingLabel(in: slice.lines)
            if demanding, slice.reading != nil, let pair = point.relation, pair.anchors == nil {
                // Keep both extracts. The model chooses a direction, and may
                // test the same association by recognition in a later draft.
                point = Concept(refs:point.refs,kind:point.kind,claim:point.claim,goal:"辨认或写出对应表达",
                                demand:.init(mode:.distinguish,required:[pair.answer],condition:pair.cue),relation:pair)
            }
            let citations = slice.lines.filter { point.refs.contains($0.id) }
            let text = citations.map(\.text).joined(separator:" ")
            if slice.hints(for:citations).contains(where:{ $0.importsDetail(point.claim,evidence:text) }) {
                outstanding.formUnion(point.refs)
                continue
            }
            let refs = Set(point.refs)
            let cells = point.relation?.value.map { [$0] } ?? point.refs
            let conditions = Set(cells.flatMap { slice.shared[$0] ?? [] })
            if !refs.isDisjoint(with:slice.blocked) || !conditions.isSubset(of:refs) ||
                (point.relation == nil && !conditions.isEmpty && point.demand?.mode == .produce) ||
                point.relation?.witnessed(in:citations) == false ||
                (point.relation != nil && point.relation?.anchors == nil && !conditions.isEmpty) ||
                (demanding && point.demand?.valid(in:citations.map(\.text)) != true) {
                outstanding.formUnion(point.refs)
                continue
            }
            if demanding && points.contains(where: { $0.repeatsProduction(point) }) { continue }
            if known.insert(point.identity).inserted {
                points.append(point)
            } else {
                for ref in point.refs { rest[ref] = "done" }
            }
        }
        if let marks = slice.reading?.overview.marks {
            for line in slice.lines where line.text.isEmpty && line.source.map(marks.contains) == true &&
                !slice.unresolved.contains(line.id) { rest[line.id] = "skip" }
        }
        outstanding.formUnion(slice.blocked)
        if demanding, slice.reading != nil {
            let examined = Set(inventory.points.flatMap(\.refs))
            for idea in original.points where examined.isDisjoint(with:idea.refs) {
                outstanding.formUnion(idea.refs)
            }
        }
        for (ids, status) in [(inventory.skip,"skip"), (inventory.examples,"examples"), (inventory.unsure,"unsure")] {
            for ref in ids {
                let disputed = original.points.contains { $0.refs.contains(ref) }
                let accepted = rest[ref] == nil && !disputed
                rest[ref] = accepted ? status : "gap"
                if accepted, let reason = inventory.decisions?.first(where:{ $0.id == ref })?.reason,
                   Exercise.safe(reason,limit:80) { reasons[ref] = reason }
            }
        }
    }
}

/// A review opening is a deliberate cut in the stream of saves. No requests run on a timer.
enum StudyComposer {
    struct Drafts: Decodable {
        let cards: [Practice]
        private enum Keys: CodingKey { case cards }
        private struct Entry: Decodable {
            let card: Practice?
            init(from decoder: Decoder) { card = try? Practice(from:decoder) }
        }
        init(from decoder: Decoder) throws {
            let data = try decoder.container(keyedBy:Keys.self)
            cards = try data.decode([Entry].self,forKey:.cards).compactMap(\.card)
        }
    }
    struct EvidenceChecks: Decodable {
        struct Check: Decodable {
            let id: Int
            let pass: Bool
            let reason: String
            let quotes: [String]?

            // Require an ordered witness for every linked passage, including secondary pages.
            // A bare verdict or quoting the question itself is not a source check.
            func grounded(in sources: [String], prompt: String) -> Bool {
                guard pass, !sources.isEmpty, let quotes, quotes.count == sources.count else { return false }
                for (quote, source) in zip(quotes, sources) {
                    let fragment = NoteFact.normalize(quote)
                    guard fragment.contains(where: { $0.isNumber || $0.isLetter }),
                          NoteFact.normalize(source).contains(fragment) else { return false }
                }
                let question = Exercise.fold(prompt)
                return !sources.allSatisfy { question.contains(Exercise.fold($0)) }
            }
        }
        let checks: [Check]
    }

    struct Audit: Decodable {
        struct Check: Decodable { let id: Int; let tested: [Int]; let why: String; let equivalent: Bool?; let witnesses: [AnswerWitness]? }
        let checks: [Check]
    }

    @discardableResult
    static func run(in book: Int64, store: CanvasStore, method: GenerationMethod,
                    independent: Bool = false, vision: VisualAccess? = nil, index: OutlineVersion? = nil, useStudyContext: Bool = false,
                    imageBudget: @escaping @Sendable () async -> Int = { LessonAccess.imageLimit },
                    remaining: @escaping @Sendable () async -> Int = { Int.max },
                    respond: @escaping IncrementalModel.Respond) async throws -> StudyCoverage {
        var visited = Set<Int64>()
        let small = method == .device
        let demanding = independent && !small
        let efficient = independent && !small
        let structured = efficient && vision?.wholePage == true
        for window in 0..<4 {
            // Leave the next window intact if even a single complete review cannot fit.
            if efficient && window > 0 {
                let available = await remaining()
                if available < (vision == nil ? 6 : 9) { break }
            }
            let images = await imageBudget()
            if structured && images == 0 { break }
            guard let input = try await store.nextSlice(in: book, excluding: visited, small: small,
                visual: vision != nil && images > 0, structured:structured && images > 0) else { break }
            let original: StudySlice
            if let index, !useStudyContext { original = try await store.orient(input, version:index, method:method) }
            else if let index, useStudyContext, vision != nil {
                original = try await store.contextualized(input,version:index,method:method)
            } else { original = input }
            visited.formUnion(original.lines.filter { !$0.context }.map { original.source($0.id).id })
            func request(_ turn: TeachingTurn) async throws -> String {
                try await store.checkRun(original)
                let hints = turn.view.map { view in
                    original.hints(for:original.lines.filter { original.source($0.id).page == view.page })
                } ?? original.hints
                let answer = try await respond(turn.guided(by:hints))
                try await store.checkRun(original)
                return answer
            }
            let read: StudySlice
            if let vision, images > 0 {
                read = try await vision.investigate(original, store:store, prioritizeDense:efficient,
                    method:structured ? method : nil, imageBudget:images, request:request)
            } else {
                read = original
            }
            let slice: StudySlice
            if let index, useStudyContext {
                slice = try await store.contextualized(read, version:index, method:method)
            } else {
                slice = read
            }
            func teach(_ turn: TeachingTurn, using lines: [StudyLine]) async throws -> String {
                let guided = try turn.guided(by:slice.hints(for:lines))
                try await store.checkRun(slice)
                let answer = try await respond(guided)
                try await store.checkRun(slice)
                return answer
            }
            let focus = slice.lines.filter { !$0.context && !$0.text.isEmpty && !slice.blocked.contains($0.id) }
            guard !focus.isEmpty || slice.reading != nil else { continue }
            let decoder = JSONDecoder()
            let draft, inventory: Inventory
            let retry = slice.retry
            let reusable = Set(slice.priorDraft.flatMap(\.refs))
            if focus.isEmpty || (retry && focus.allSatisfy({ reusable.contains($0.id) })) {
                draft = Inventory(reusing:focus.isEmpty ? [] : slice.priorDraft)
                inventory = draft
            } else {
                let first = try await teach(.inventory(slice.lines,demanding:demanding,recover:retry),using:slice.lines)
                draft = try decoder.decode(Inventory.self, from: Data(first.utf8))
                let checked = try await teach(.inventory(slice.lines,previous:draft,
                    accountForGaps:demanding || !slice.hints.isEmpty,demanding:demanding,recover:retry),using:slice.lines)
                inventory = try decoder.decode(Inventory.self,from:Data(checked.utf8))
            }
            var result = StudyResult(inventory, original: draft, in: slice, demanding:demanding)
            let dense = slice.lines.count > 8 && slice.lines.allSatisfy { $0.text.utf8.count <= 160 }
            let grouped = result.points.allSatisfy { $0.relation?.anchors != nil }
            let size = small ? 3 : retry ? (slice.round > 1 ? 3 : 5) : efficient && dense ? (grouped ? 12 : 10) : 5
            let goals = result.points.enumerated().map { Objective(id: $0.offset + 1, point: $0.element) }
            do {
                let batches = stride(from:0,to:goals.count,by:size).map { Array(goals.dropFirst($0).prefix(size)) }
                var repairs = [[String]](repeating:[],count:batches.count)
                var omitHints = Set<Int>()
                var solved = Set<String>()
                let schedule = batches.indices.flatMap { [($0,0),($0,1)] }
                // Finish first passes before spending a second attempt on one difficult group.
                let order = efficient ? schedule.filter { $0.1 == 0 } + schedule.filter { $0.1 == 1 } : schedule
                for (batch,attempt) in order {
                    let missing = batches[batch].filter { !result.covered.contains($0.id) }
                    guard !missing.isEmpty else { continue }
                    if efficient {
                        let available = await remaining()
                        if available < 4 && !(available == 3 && attempt == 0 && missing.allSatisfy({ $0.point.relation != nil })) { break }
                        if attempt > 0 && dense && !result.cards.isEmpty && slice.hasMore && available >= 9 { break }
                    }
                    var feedback = repairs[batch]
                    defer { repairs[batch] = feedback }
                    let refs = Set(missing.flatMap(\.point.refs))
                    let lines = slice.lines.filter { refs.contains($0.id) }
                    let language = IndexedLanguage.consensus(lines.map { slice.languages[slice.source($0.id).page] })
                    var candidates = [Practice]()
                    if retry && attempt == 0 {
                        feedback.append("第\(slice.round+1)轮。分开尚未完成的目标。改换问法，保留完整条件。对应项优先出独立单选辨析，题面给出原文中的 cue，正确选项用另一端原文，两个干扰项要明确排除。")
                    }
                    if efficient && attempt == 0 && !retry {
                        candidates = RecallRelation.exercises(missing)
                    }
                    let assigned = Set(candidates.flatMap(\.targets))
                    let rest = missing.filter { !assigned.contains($0.id) }
                    if !rest.isEmpty {
                        let refs = Set(rest.flatMap(\.point.refs))
                        let sources = lines.filter { refs.contains($0.id) }
                        let answer = try await teach(.compose(sources, rest, retry:feedback, language:language,
                                                              efficient:efficient), using:omitHints.contains(batch) ? [] : sources)
                        candidates += (try? decoder.decode(Drafts.self,from:Data(answer.utf8)))?.cards ?? []
                    }
                    feedback.removeAll()
                    let allowed = Set(missing.map(\.id))
                    var pairs = [(Practice, LessonPoint)]()
                    for candidate in candidates.prefix(8) {
                        let cited = Set(missing.filter { candidate.targets.contains($0.id) }.flatMap(\.point.refs))
                        let own = lines.filter { cited.contains($0.id) }
                        let hints = slice.hints(for:own)
                        let condition = IndexedLanguage.consensus(own.map { line in
                            hints.first { $0.page == line.page }?.language
                        })
                        let source = own.map(\.text).joined(separator:" ")
                        guard !hints.contains(where: { hint in
                            hint.copiesMetadata(in:candidate.prompt,evidence:source) || ([candidate.solution] + candidate.wrong).contains {
                                hint.containsOnlyInIndex($0,evidence:source) || hint.importsDetail($0,evidence:source)
                            }
                        }) else {
                            omitHints.insert(batch)
                            feedback.append("目标 \(candidate.targets) 含有仅见于索引的背景内容。仅根据本题引文重新命题，去掉额外标签。")
                            continue
                        }
                        let card = candidate.oriented(to:condition ?? language)
                        guard own.allows(card), let point = card.validated(allowed) else { continue }
                        if missing.contains(where: { goal in
                            guard card.targets.contains(goal.id), let anchors = goal.point.relation?.anchors else { return false }
                            return !anchors.allSatisfy { StudyDemand.contains($0.quote,in:card.prompt) }
                        }) {
                            feedback.append("保留每个限定词原文并逐项要求作答。")
                            continue
                        }
                        if demanding && missing.contains(where: {
                            card.targets.contains($0.id) && $0.point.demand?.fits(card) != true
                        }) {
                            feedback.append("目标 \(card.targets) 的方向、必答内容或保密性不符。明确要求学生写全必答成分，不能预先给出。")
                            continue
                        }
                        if slice.withdrawn.contains(Exercise.fold(point.question)) {
                            feedback.append("改用另一种练习方式，重新设计题干。")
                            continue
                        }
                        var numbered = LessonPoint(source: pairs.count + 1, cue: "", answer: "", question: point.question)
                        numbered.exercise = point.exercise
                        pairs.append((card, numbered))
                    }
                    if missing.contains(where:{ $0.point.relation != nil && $0.point.demand?.mode == .distinguish }) {
                        feedback.append("直接对应项有歧义时，改为单选辨析，每个目标单独出题。准确展示 cue，正确选项取 answer 原文。")
                    }
                    feedback.append("上次未通过或未真正练到，请调整问题，明确条件，能独立作答。")
                    guard !pairs.isEmpty else { continue }
                    // Recompute after candidate filtering and again after independent solving.
                    func reviewLines(_ practices: [Practice]) -> [StudyLine] {
                        let targets = Set(practices.flatMap(\.targets))
                        let cited = Set(missing.filter { targets.contains($0.id) }.flatMap(\.point.refs))
                        return lines.filter { cited.contains($0.id) }
                    }
                    let audit: String
                    var answers = [IndependentSolution]()
                    if independent {
                        var admitted = [(Practice, LessonPoint)]()
                        // One public task per request, even for a dense page. Keep room
                        // for comparison and proof before accepting another task.
                        for (candidate, point) in pairs {
                            if efficient, await remaining() < 3 { break }
                            let publicTurn = try TeachingTurn.solve(point)
                            guard slice.reading == nil || solved.insert(publicTurn.prompt).inserted else { continue }
                            let response = try await teach(publicTurn, using:[])
                            guard let solution = try? decoder.decode(IndependentSolution.self, from: Data(response.utf8)),
                                  let exercise = point.exercise, solution.admissible(for: exercise) else {
                                feedback.append("目标 \(candidate.targets) 独立试答未通过。重新核对条件、歧义和答案，改为自足的短题。")
                                continue
                            }
                            var normalized = candidate
                            normalized.prompt = point.question
                            normalized.solution = exercise.solution
                            normalized.wrong = exercise.wrong
                            var numbered = LessonPoint(source: admitted.count + 1, cue: "", answer: "", question: point.question)
                            numbered.exercise = exercise
                            admitted.append((normalized, numbered))
                            answers.append(solution)
                        }
                        pairs = admitted
                        guard !pairs.isEmpty else { continue }
                        audit = try await teach(.compare(lines, missing, pairs.map(\.0), with: answers), using:reviewLines(pairs.map(\.0)))
                    } else {
                        audit = try await teach(.verify(lines, missing, pairs.map(\.0)), using:reviewLines(pairs.map(\.0)))
                    }
                    guard let checks = try? decoder.decode(Audit.self, from: Data(audit.utf8)).checks,
                          let approved = try? TeachingTurn.approved(pairs.map(\.1), from: audit) else { continue }
                    var reviewedCards = [StudyResult.Card]()
                    for (i, pair) in pairs.enumerated() {
                        let card = pair.0
                        let rows = checks.filter { $0.id == i + 1 }
                        guard rows.count == 1, let row = rows.first,
                              (!independent || row.equivalent == true),
                              Set(row.tested) == Set(card.targets), row.tested.count == card.targets.count,
                              let reviewed = approved.first(where: {
                                  $0.source == i + 1
                              }), let exercise = reviewed.exercise,
                              !result.cards.contains(where: { Exercise.fold($0.prompt) == Exercise.fold(reviewed.question) }),
                              result.covered.isDisjoint(with: card.targets)
                        else {
                            if attempt == 0, let why = rows.first?.why, Exercise.safe(why, limit: 160) {
                                if !slice.hints.isEmpty, rows.first?.equivalent == false {
                                    feedback.append("目标 \(card.targets) 两次答案范围不一致。改换提问方向，把限定条件写入题干，请学生给出对应的术语、关系或原句，避免要求列全项目。")
                                } else {
                                    feedback.append(why)
                                }
                            }
                            continue
                        }
                        if demanding && !AnswerWitness.complete(row.witnesses,
                            for:missing.filter { card.targets.contains($0.id) },card:card,attempt:answers[i]) {
                            feedback.append("目标 \(card.targets) 缺少必答证据。请让两次解答都必须逐项给出完整成分，公开必要条件，禁止暗示。")
                            continue
                        }
                        // Direct recall needs no additional rule invented by the reviewer.
                        // Preserve reasoning for transfer, inference and calculation tasks.
                        var final = exercise
                        let matched = missing.filter { card.targets.contains($0.id) }
                        if independent, exercise.calculation == nil,
                           matched.allSatisfy({ $0.point.kind == "fact" }) {
                            let refs = Set(matched.flatMap(\.point.refs))
                            let passages = lines.filter { refs.contains($0.id) }.map(\.text)
                            let excerpt = "笔记依据　" + passages.joined(separator: " ｜ ")
                            if exercise.canExplainByCiting(passages), Exercise.safe(excerpt, limit: 200) {
                                final.explanation = excerpt
                            }
                        }
                        reviewedCards.append(.init(targets: card.targets, prompt: reviewed.question, exercise: final))
                    }
                    guard !reviewedCards.isEmpty else { continue }
                    let proof = try await teach(.evidenceCheck(reviewedCards, goals: missing, lines: lines, independent: independent), using:[])
                    guard var checks = try? decoder.decode(EvidenceChecks.self, from: Data(proof.utf8)).checks else { continue }
                    if independent {
                        // If a positive verdict cites a paraphrase, request a source-first
                        // transcription once. A veto is final for this draft.
                        let invalid = reviewedCards.indices.filter { i in
                            let rows = checks.filter { $0.id == i + 1 }
                            let card = reviewedCards[i]
                            return rows.count == 1 && rows[0].pass &&
                                (!rows[0].grounded(in: card.evidence(for: missing, in: lines), prompt: card.prompt)
                                 || !card.provesCompounds(rows[0].quotes,goals:missing,lines:lines))
                        }
                        if !invalid.isEmpty, await remaining() > 0 {
                            let reply = try await teach(.transcribe(invalid.map { reviewedCards[$0] }, goals: missing, lines: lines), using:[])
                            if let fixed = try? decoder.decode(EvidenceChecks.self, from: Data(reply.utf8)) {
                                for (i, index) in invalid.enumerated() {
                                    let rows = fixed.checks.filter { $0.id == i + 1 }
                                    guard rows.count == 1 else { continue }
                                    let row = rows[0]
                                    checks.removeAll { $0.id == index + 1 }
                                    checks.append(.init(id:index + 1, pass:row.pass, reason:row.reason, quotes:row.quotes))
                                }
                            }
                        }
                    }
                    for (index, card) in reviewedCards.enumerated() {
                        let matches = checks.filter { $0.id == index + 1 }
                        guard matches.count == 1, let check = matches.first else { continue }
                        let evidence = card.evidence(for: missing, in: lines)
                        if !check.grounded(in: evidence, prompt: card.prompt) ||
                            !card.provesCompounds(check.quotes,goals:missing,lines:lines) {
                            if !check.pass && Exercise.safe(check.reason, limit: 160) { feedback.append(check.reason) }
                            else if independent {
                                feedback.append("上次证据未能逐一核实。每个目标分开出题，补足必要语境，勿额外引申。")
                            } else { feedback.append("只问引文直接支持的内容，避免复述所有已知条件。") }
                            continue
                        }
                        guard result.covered.isDisjoint(with: card.targets),
                              !result.cards.contains(where: { Exercise.fold($0.prompt) == Exercise.fold(card.prompt) })
                        else { continue }
                        result.cards.append(card)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if independent { result.deferRepeatedCombinations() }
                try await store.publish(result, for: slice, method: method)
                throw error
            }
            if independent { result.deferRepeatedCombinations() }
            try await store.publish(result, for: slice, method: method)
        }
        return try await store.coverage(in: book)
    }
}
