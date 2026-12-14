import Foundation
import Testing

@testable import EncreCore

// The recognizer and generator are deterministic here. Saving, claims, replay, validation,
// evidence, card identities and historical state go through the production implementations.
private actor Requests {
    private(set) var seen = [LessonRequest]()
    func record(_ request: LessonRequest) { seen.append(request) }
}

private func handwriting(_ lines: [String]) throws -> HandwritingPage {
    let strokes = try lines.enumerated().map { i, text -> InkStroke in
        let region = try #require(PageRegion(x: 0.1, y: 0.09 + Double(i) * 0.064, width: 0.67, height: 0.03))
        return InkStroke(
            id: UUID(uuidString: "501FDF63-2E86-4256-B57D-C3B6FD4756A3")!,
            region: region, geometry: Data(text.utf8))
    }
    return HandwritingPage(strokes: strokes) { lines[$0[0]] }
}

func agent(_ store: CanvasStore, _ model: IncrementalModel) -> AgentRuntime {
    let indexer = HandwritingIndexer(version: "sim") { data in
        try handwriting(JSONDecoder().decode([String].self, from: data))
    }
    let engine = LearningEngine(
        parser: 2, geometry: { _ in throw TestError.snapshot }, read: { _, _ in throw TestError.snapshot },
        lesson: model, propose: { _ in
            Issue.record("Unexpected legacy per-line inference")
            return nil
        })
    return AgentRuntime(
        store: store, settle: 0, render: mask, extract: LocalSample.extract, handwriting: indexer,
        learning: engine)
}

func write(
    _ lines: [String], to page: Int64, at url: URL, with model: IncrementalModel
) async throws -> StudyOverview {
    let store = CanvasStore(databaseURL: url)
    let current = try await store.drawing(for: page)
    let rev = try await store.save(JSONEncoder().encode(lines), for: page, expecting: current.revision)
    let runtime = agent(store, model)
    await runtime.resume()
    try await eventually {
        try await store.studyOverview().analyses.contains { $0.pageID == page && $0.revision == rev && $0.state == .completed }
    }
    await runtime.suspend()
    return try await CanvasStore(databaseURL: url).studyOverview()
}

@Test func modelSeesOnlyNewInkAndLimitedContextAcrossRestarts() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let log = Requests()
        let model = IncrementalModel(available: { true }) { request in
            await log.record(request)
            return request.changed.compactMap { line in
                let text = line.text
                if text == "Chapitre" { return nil }
                let fields = text.split(separator: " ")
                return LessonPoint(
                    source: line.id, support: 0, cue: String(fields.first!),
                    recall: "\(fields.first!) est 【\(fields.last!)】.")
            }
        }
        let original = ["Chapitre", "Marie est médecin", "Luc est boulanger"]
        let first = try await write(original, to: page, at: url, with: model)
        #expect(first.cards.count == 2 && first.suggestions.isEmpty)
        let card = try #require(first.cards.first { $0.item.answer == "médecin" })
        #expect(card.item.method == .device)
        let due = try await store.rate(card, grade: .good, eventID: UUID(), at: baseline)
        _ = try await write(original, to: page, at: url, with: model)
        let update = ["Chapitre", "Marie est médecin", "Luc est infirmier", "Emma est médecin"]
        let next = try await write(update, to: page, at: url, with: model)
        let retained = try #require(next.cards.first { $0.id == card.id })
        #expect(retained.reviewCount == 1 && retained.due == due)
        #expect(next.cards.count == 3 && !next.cards.contains { $0.item.answer == "boulanger" })
        #expect(next.cards.filter { $0.batch == retained.batch }.count == 1)
        let calls = await log.seen
        #expect(calls.count == 2)
        #expect(calls.last?.changed.map(\.text) == Array(update.suffix(2)))
        #expect(calls.last?.changed.map(\.revised) == [true, false])
        #expect(calls.last?.nearby.map(\.text) == ["Marie est médecin"])
        #expect(try calls.last?.json().contains("boulanger") == false)
        let empty = try await write([], to: page, at: url, with: model)
        #expect(empty.cards.isEmpty && empty.recentReviews.count == 1)
        #expect(await log.seen.count == 2)
    }
}

@Test func continuationUsesBothSourcesAndDisappearsWhenEitherIsErased() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let model = IncrementalModel(available: { true }) { request in
            guard let heading = request.nearby.first else { return [] }
            return [
                LessonPoint(source: heading.id, support: request.changed[0].id,
                            cue: "dépendre", answer: "de", question: "dépendre 后应跟介词 ___。")
            ]
        }
        let line = "表达依赖时，dépendre"
        let note = "后应跟介词 de。"
        let draft = try await write([line], to: page, at: url, with: model)
        #expect(draft.cards.isEmpty)
        let linked = try await write([line, note], to: page, at: url, with: model)
        let card = try #require(linked.cards.first)
        #expect(card.item.evidence?.focus.text == line && card.item.evidence?.note?.text == note)
        let again = try await write([line, note], to: page, at: url, with: model)
        #expect(again.cards.first?.id == card.id)
        let erased = try await write([line], to: page, at: url, with: model)
        #expect(erased.cards.isEmpty)
        _ = try await write([line, note], to: page, at: url, with: model)
        let removed = try await write([note], to: page, at: url, with: model)
        #expect(removed.cards.isEmpty)
    }
}

@Test func multipleAnchoredFactsOneLineAndNoRepeatedEmptyDecisions() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let log = Requests()
        let model = IncrementalModel(available: { true }) { request in
            await log.record(request)
            guard request.changed.contains(where: { $0.text.contains("chat") }) else { return [] }
            return [
                LessonPoint(source: 1, cue: "chat", answer: "猫", question: "chat 的意思是 ___"),
                LessonPoint(source: 1, cue: "chien", answer: "狗", question: "chien 的意思是 ___"),
                LessonPoint(source: 1, cue: "chat", answer: "猫", question: "chat 指 ___"),
            ]
        }
        let line = "学到 chat 是猫，chien 是狗。"
        let first = try await write([line, "Carnet"], to: page, at: url, with: model)
        #expect(first.cards.count == 2)
        let more = try await write([line, "Carnet", "Cours"], to: page, at: url, with: model)
        #expect(Set(first.cards.map(\.id)) == Set(more.cards.map(\.id)))
        let requests = await log.seen
        #expect(requests.last?.changed.map(\.text) == ["Cours"])
        #expect(requests.count == 2)
    }
}

@Test func delayedModelCannotPublishAfterRevisionHasChanged() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let (started, start) = AsyncStream<Void>.makeStream()
        let (finish, gate) = AsyncStream<Void>.makeStream()
        let model = IncrementalModel(available: { true }) { request in
            let answer = request.changed[0].text.hasSuffix("froid") ? "froid" : "chaud"
            if answer == "froid" {
                start.finish()
                for await _ in finish {}
            }
            return [LessonPoint(source: 1, cue: "Il fait", answer: answer, question: "Il fait ___.")]
        }
        let runtime = agent(store, model)
        try await store.save(JSONEncoder().encode(["Il fait froid"]), for: page, expecting: 0)
        await runtime.resume()
        for await _ in started {}
        try await store.save(JSONEncoder().encode(["Il fait chaud"]), for: page, expecting: 1)
        await runtime.requestHandwriting(pageID: page)
        gate.finish()
        try await eventually { try await store.studyOverview().cards.first?.item.answer == "chaud" }
        await runtime.suspend()
        let db = try Connection(url: url)
        #expect(try db.query("SELECT answer FROM study_questions") { SQLRow($0).text(0) } == ["chaud"])
        #expect(try await store.lessonMemory(page: page)?.revision == 2)
    }
}

@Test func modelFailureDoesNotRequeueOnEveryEditAndRetryOnlySeesFailedInput() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let log = Requests()
        let first = IncrementalModel(available: { true }) { request in
            await log.record(request)
            throw TestError.timeout
        }
        let text = "la vigne = 葡萄藤"
        let state = try await write([text], to: page, at: url, with: first)
        let original = try #require(state.cards.first)
        #expect(state.analyses.first?.message != nil && original.item.method == .pairing)
        let due = try await store.rate(original, grade: .good, eventID: UUID(), at: baseline)
        let working = IncrementalModel(available: { true }) { request in
            await log.record(request)
            return request.changed.map { line in
                line.text == text
                    ? LessonPoint(source: line.id, cue: "la vigne", answer: "葡萄藤", question: "la vigne 指 ___。")
                    : LessonPoint(source: line.id, cue: "le vin", answer: "葡萄酒", question: "le vin 指 ___。")
            }
        }
        let more = try await write([text, "课上听到 le vin 是葡萄酒"], to: page, at: url, with: working)
        #expect(more.cards.count == 2)
        #expect(await log.seen.last?.changed.count == 1)
        try await store.retryAnalysis(pageID: page)
        let runtime = agent(store, working)
        await runtime.resume()
        try await eventually { try await store.studyOverview().analyses.first?.state == .completed }
        await runtime.suspend()
        let current = try await store.studyOverview()
        #expect(current.analyses.first?.message == nil)
        #expect(current.cards.count == 2 && current.cards.allSatisfy { $0.item.method == .device })
        let kept = try #require(current.cards.first { $0.id == original.id })
        #expect(kept.reviewCount == 1 && kept.due == due)
        #expect(await log.seen.last?.changed.map(\.text) == [text])
        #expect(await log.seen.count == 3)
    }
}

@Test func offlineFallbackKeepsModelWorkAndNeverOverwritesEditedQuestions() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let text = "La terre est ronde"
        let log = Requests()
        let model = IncrementalModel(available: { true }) { request in
            await log.record(request)
            return [LessonPoint(source: 1, cue: "terre", answer: "ronde", question: "La terre est ___.")]
        }
        let result = try await write([text], to: page, at: url, with: model)
        let unavailable = IncrementalModel(available: { false }) { _ in
            Issue.record("Unavailable provider was invoked")
            throw TestError.timeout
        }
        let offline = try await write([text, "Pluie"], to: page, at: url, with: unavailable)
        #expect(offline.cards.map(\.id) == result.cards.map(\.id))
        let candidate = try #require(offline.suggestions.first)
        try await store.edit(candidate, question: "自拟问题", answer: "用户答案")
        let next = try await write([text, "Pluie", "le vent = 风"], to: page, at: url, with: model)
        #expect(next.cards.count == 2)
        #expect(next.suggestions.first?.question == "自拟问题")
        #expect(await log.seen.last?.changed.map(\.text) == ["le vent = 风"])
    }
}

@Test func uneditedFallbackCanSupportContinuationButAnEditedOneStaysPrivate() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let head = "Pour répondre à quelqu’un"
        let tail = "il faut une réponse."
        let failed = IncrementalModel(available: { true }) { _ in throw TestError.timeout }
        let pending = try await write([head], to: page, at: url, with: failed)
        #expect(pending.suggestions.count == 1 && pending.cards.isEmpty)
        #expect(try await store.priorEvidence(page: page, protectedOnly: true).isEmpty)
        let log = Requests()
        let next = IncrementalModel(available: { true }) { request in
            await log.record(request)
            return []
        }
        let change = try await write([head, tail], to: page, at: url, with: next)
        #expect(await log.seen.first?.nearby.map(\.text) == [head])
        let question = try #require(change.suggestions.first)
        try await store.edit(question, question: "My question", answer: "My own answer")
        let final = try await write([head, tail, "Comme ça."], to: page, at: url, with: next)
        #expect(await log.seen.last?.nearby.allSatisfy { $0.text != head } == true)
        #expect(final.suggestions.first?.question == "My question")
    }
}

@Test func longLessonCanSpanBatchBoundaryWithoutReaskingOldLines() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let log = Requests()
        let model = IncrementalModel(available: { true }) { request in
            await log.record(request)
            guard let start = request.nearby.first(where: { $0.text == "Le soleil est" }) else { return [] }
            return [LessonPoint(source: start.id, support: 1,
                                cue: "soleil", answer: "étoile", question: "Le soleil est une ___.")]
        }
        let text = ["Sciences", "Vendredi", "Astronomie", "Le soleil est", "une étoile."]
        let result = try await write(text, to: page, at: url, with: model)
        let card = try #require(result.cards.first)
        #expect(card.item.evidence?.focus.text == text[3] && card.item.evidence?.note?.text == text[4])
        _ = try await write(text, to: page, at: url, with: model)
        let calls = await log.seen
        #expect(calls.map(\.changed.count) == [4, 1])
        #expect(calls.flatMap(\.changed).map(\.text) == text)
        #expect(calls.allSatisfy { $0.nearby.count <= 2 })
        let erased = try await write(Array(text.dropLast()), to: page, at: url, with: model)
        #expect(erased.cards.isEmpty)
        #expect(await log.seen.count == 2)
    }
}

@Test func guardAgainstUntrustedNumbersNeighborsAndAlteredConditions() throws {
    let text = "Rome est en Italie. 旅行笔记"
    let focus = Fragment(text, at: try #require(PageRegion(x: 0.1, y: 0.1, width: 0.6, height: 0.04)))
    let near = Fragment("Rome compte 12 portes.", at: try #require(PageRegion(x: 0.1, y: 0.16, width: 0.6, height: 0.04)))
    func input(_ fragment: Fragment) -> StudyInput {
        StudyInput(key: fragment.text, evidence: Evidence(origin: .handwriting, focus: fragment, line: [], context: "", note: nil))
    }
    let batch = try #require(LessonBatch.make(changed: [input(focus)], context: [input(near)], previous: []).first)
    func point(_ question: String, _ answer: String = "Italie", source: Int = 1, support: Int = 0) -> LessonPoint {
        LessonPoint(source: source, support: support, cue: "Rome", answer: answer, question: question)
    }
    let q = "Rome est en ___."
    let invalid = [
        point(q, source: Int.min), point(q, source: Int.max), point(q, support: -1), point(q, support: 1),
        point("Rome compte ___ portes.", "12", source: 2), point(q, "France"), point(q, "Ita"),
        point("Rome est en ___ en 2021."), point("Rome est en ___ à Paris."), point("Rome 是 ___ 的首都。"),
        point("Rome est en ___ ou en ITALIE ?"), point("Rome ___ en ___."),
        point("Rome ___ \u{202E}"), point("Rome + ___"), point("Rome est en Italie."),
        point("Rome est en ___ https://example.org"), point("Rome est en ___ \rRome")
    ]
    #expect(batch.validated(invalid).isEmpty)
    #expect(batch.validated([point(q)]).count == 1)
    #expect(LessonPoint(source: 1, support: 0, cue: "bad", recall: "【a】【b】") == nil)
}

@Test func retryCannotOverrideAnEditMadeWhileTheModelIsRunning() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let failed = IncrementalModel(available: { true }) { _ in throw TestError.timeout }
        let text = "La neige est blanche."
        let pending = try await write([text], to: page, at: url, with: failed)
        let draft = try #require(pending.suggestions.first)
        let (started, start) = AsyncStream<Void>.makeStream()
        let (finish, gate) = AsyncStream<Void>.makeStream()
        let model = IncrementalModel(available: { true }) { _ in
            start.finish()
            for await _ in finish {}
            return [LessonPoint(source: 1, cue: "neige", answer: "blanche", question: "La neige est ___.")]
        }
        try await store.retryAnalysis(pageID: page)
        let runtime = agent(store, model)
        await runtime.resume()
        for await _ in started {}
        try await store.edit(draft, question: "Quelle couleur ?", answer: "blanche")
        gate.finish()
        try await eventually { try await store.studyOverview().analyses.first?.state == .completed }
        await runtime.suspend()
        let result = try await store.studyOverview()
        #expect(result.cards.isEmpty)
        #expect(result.suggestions.first?.question == "Quelle couleur ?")
        #expect(try await store.lessonMemory(page: page)?.facts.isEmpty == true)
    }
}

@Test func administrativeTextAndUnresolvedGuessesNeverBecomeReviewCards() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let lines = ["下周：带录音机", "Journal : 15/04", "我猜这里应该是山顶", "半夜别忘了关窗"]
        let noisy = IncrementalModel(available: { true }) { _ in
            [LessonPoint(source: 3, cue: "这里", answer: "山顶", question: "这里应该是___。"),
             LessonPoint(source: 4, cue: "半夜", answer: "关窗", question: "半夜别忘了___。")]
        }
        let result = try await write(lines, to: page, at: url, with: noisy)
        #expect(result.cards.isEmpty && result.suggestions.isEmpty)
        let offline = IncrementalModel(available: { false }) { _ in throw TestError.timeout }
        let other = try await store.appendPage(to: try #require(try await store.notebooks().first).id, paper: .plain)
        let later = try await write(lines, to: other, at: url, with: offline)
        #expect(later.cards.isEmpty && later.suggestions.isEmpty)
    }
}

@Test func silentOmissionCanBeFilledWithoutSplittingFreeProseOrSwappingSenses() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let model = IncrementalModel(available: { true }) { _ in
            [LessonPoint(source: 2, cue: "pied", answer: "手", question: "pied 的意思是___。"),
             LessonPoint(source: 2, cue: "main", answer: "手", question: "main 的意思是___。")]
        }
        let result = try await write([
            "un banc 长椅", "pied 指脚，main 指手。", "le bleu 在这里是另一种颜色", "液态 → 气态：汽化"
        ], to: page, at: url, with: model)
        #expect(result.cards.count == 3)
        #expect(result.cards.contains { $0.item.answer == "长椅" && $0.item.method == .pairing })
        #expect(result.cards.contains { $0.item.answer == "手" && $0.item.question.contains("main") && $0.item.method == .device })
        #expect(result.cards.contains { $0.item.answer == "汽化" && $0.item.question.contains("液态 → 气态") })
    }
}

@Test func shortTranslationIsNotAnInstructionAndARealQuestionCanContainPunctuation() throws {
    let left = Fragment("se souvenir de", at: try #require(PageRegion(x: 0.08, y: 0.1, width: 0.27, height: 0.03)))
    let right = Fragment("记得", at: try #require(PageRegion(x: 0.39, y: 0.1, width: 0.10, height: 0.03)))
    let input = StudyInput(key: "pair", evidence: Evidence(origin: .handwriting, focus: left, line: [], context: "", note: right))
    let batch = try #require(LessonBatch.make(changed: [input], context: [], previous: []).first)
    let point = LessonPoint(source: 1, cue: "se souvenir de", answer: "记得", question: "se souvenir de 的意思是 ___。")
    #expect(batch.validated([point]).count == 1)
    #expect(NoteFact.extract(input).first?.suitableForReview == true)
    #expect(!LessonQuality.excluded("明天用法语表示为 demain"))
    #expect(!LessonQuality.excluded("别忘了 ＝ n’oublie pas"))
    #expect(LessonQuality.excluded("记得明天带伞"))
}

@Test func contrastClauseDoesNotDuplicateARewrittenTermAcrossPages() async throws {
    try await withStudyStore { store, url in
        let notebook = try #require(try await store.notebooks().first)
        let one = try #require(notebook.lastPageID)
        let two = try await store.appendPage(to: notebook.id, paper: .plain)
        let model = IncrementalModel(available: { true }) { input in
            let prompt = input.changed[0].text.contains("，") ? "发音课上，la mer 指海，la mère 指___。" : "la mère 指___。"
            return [LessonPoint(source: 1, cue: "la mère", answer: "母亲", question: prompt)]
        }
        let first = try await write(["发音课上，la mer 指海，la mère 指母亲。"], to: one, at: url, with: model)
        let card = try #require(first.cards.first)
        let due = try await store.rate(card, grade: .good, eventID: UUID(), at: baseline)
        let next = try await write(["la mère = 母亲"], to: two, at: url, with: model)
        #expect(next.cards.map(\.id) == [card.id])
        let moved = try await write([], to: one, at: url, with: model)
        let survivor = try #require(moved.cards.first)
        #expect(survivor.id == card.id && survivor.item.source.pageID == two)
        #expect(survivor.reviewCount == 1 && survivor.due == due)
    }
}

@Test func grammarCueMayBeSplitByItsConditionButCannotLoseAWord() throws {
    let f = Fragment("entrer 变位，用 nous 时是 nous entrons。", at: try #require(
        PageRegion(x: 0.1, y: 0.22, width: 0.6, height: 0.03)))
    let input = StudyInput(key: "test", evidence: Evidence(origin: .handwriting, focus: f, line: [], context: "", note: nil))
    let batch = try #require(LessonBatch.make(changed: [input], context: [], previous: []).first)
    func candidate(_ q: String) -> LessonPoint {
        LessonPoint(source: 1, cue: "entrer 变位", answer: "nous entrons", question: q)
    }
    #expect(batch.validated([candidate("entrer 的 nous 变位是___。")]).count == 1)
    #expect(batch.validated([candidate("变位是 ___。"), candidate("entrer ___ 变位。"),
                             candidate("entrer 的 nous 是___。")]).isEmpty)
}

@Test func smallMarginGlossRequiresUniqueSameLineAlignmentAndAnUnclaimedTarget() throws {
    func input(_ s: String, _ x: Double, _ y: Double) throws -> StudyInput {
        let region = try #require(PageRegion(x: x, y: y, width: 0.15, height: 0.035))
        return StudyInput(key: s, evidence: Evidence(origin: .handwriting, focus: Fragment(s, at: region),
                                                    line: [], context: "", note: nil))
    }
    let left = try input("demain", 0.12, 0.2)
    let right = try input("明天", 0.38, 0.201)
    let task = try input("明天开会", 0.38, 0.4)
    let batch = try #require(LessonBatch.make(changed: [right], context: [left, task], previous: []).first)
    let recovered = batch.omittedGlosses(after: [])
    #expect(recovered.first?.cue == "demain" && recovered.first?.answer == "明天")
    #expect(batch.omittedGlosses(after: recovered).isEmpty)
    let unpaired = try #require(LessonBatch.make(changed: [task], context: [left], previous: []).first)
    #expect(unpaired.omittedGlosses(after: []).isEmpty)
    let extra = try input("日期", 0.46, 0.201)
    let ambiguous = try #require(LessonBatch.make(changed: [left, right, extra], context: [], previous: []).first)
    #expect(ambiguous.omittedGlosses(after: []).isEmpty)
}

@Test func buildNineUpgradeKeepsGradedCardAndRequestsOnlyNewProse() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let old = "le lac = 湖泊"
        let bytes = try JSONEncoder().encode([old])
        _ = try await store.save(bytes, for: page, expecting: 0)
        let step = try await store.nextAnalysis(at: baseline, settle: 0, queue: .learning("old"), discovery: [.page(page)])
        guard case .run(let job) = step else { throw TestError.noJob }
        let ink = try handwriting([old])
        let line = try #require(ink.lines().first)
        let input = StudyInput.notes([RecognizedLine(line: line, text: old)])
        _ = try await store.finishLearning(job, unchanged: [], drafts: [], facts: input.flatMap(NoteFact.extract), at: baseline)
        let first = try #require(try await store.studyOverview().cards.first)
        let due = try await store.rate(first, grade: .good, eventID: UUID(), at: baseline)
        let db = try Connection(url: url)
        try db.run("ALTER TABLE learning_jobs DROP COLUMN lesson")
        try db.run("PRAGMA user_version=6")
        let prose = "Le lac est profond."
        let requests = Requests()
        let model = IncrementalModel(available: { true }) { input in
            await requests.record(input)
            return [LessonPoint(source: 1, cue: "lac", answer: "profond", question: "Le lac est ___.")]
        }
        let now = try await write([old, prose], to: page, at: url, with: model)
        #expect(await requests.seen.first?.changed.map(\.text) == [prose])
        #expect(now.cards.count == 2 && now.recentReviews.count == 1)
        let existing = try #require(now.cards.first { $0.id == first.id })
        #expect(existing.reviewCount == 1 && existing.due == due && existing.item.method == .pairing)
        #expect(try db.query("PRAGMA foreign_key_check") { _ in 1 }.isEmpty)
    }
}
