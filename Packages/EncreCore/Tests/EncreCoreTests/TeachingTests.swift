import Foundation
import Testing

@testable import EncreCore

private let train = "le train = 火车"
private let choice = """
    {"source":1,"support":0,"cue":"le train","anchor":"火车","kind":"choice",
     "prompt":"旅客说 Je prends le train. 他坐什么？","solution":"火车","wrong":["公交车","飞机"]}
    """
private let translation = """
    {"source":1,"support":0,"cue":"火车","anchor":"le train","kind":"translate",
     "prompt":"用法语表达‘我乘火车’。","solution":"Je prends le train.","wrong":[]}
    """
private let accepted = #"{"checks":[{"id":1,"supported":true,"pass":true,"pick":"火车","why":"train 在这里指火车。"}]}"#
private let openCheck = #"{"checks":[{"id":1,"supported":true,"pass":true,"why":"注意动词要随主语变化。"}]}"#

private func practice(_ draft: String, _ result: String = accepted) -> IncrementalModel {
    .teaching(available: { true }) { step in
        switch step.purpose {
        case .draft: return "{\"cards\":[\(draft)]}"
        case .audit: return result
        case .inventory, .inspect, .compose, .verify, .evidenceCheck, .survey, .readInk, .solve, .compareSolution, .feedback, .chapters: throw TestError.snapshot
        }
    }
}

@Test func choiceRequiresAUniqueBlindPickAndBothChecks() async throws {
    let points = try TeachingTurn.proposals(from: "{\"cards\":[\(choice)]}")
    let input = LessonRequest(changed: [.init(id: 1, x: 4, y: 8, text: train, margin: nil, revised: false)],
                              nearby: [.init(id: 2, x: 6, y: 15, text: "Unrelated", margin: nil, revised: nil)])
    let audit = try TeachingTurn.audit(input, points)
    #expect(!audit.prompt.contains("Unrelated"))
    #expect(!["solution", "proposed", "wrong", "pick", "answer"].contains(where: audit.prompt.contains))
    #expect(audit.prompt.contains("飞机") && audit.prompt.contains("火车") && audit.prompt.contains("公交车"))
    for invalid in [
        accepted.replacingOccurrences(of: "true", with: "false"),
        accepted.replacingOccurrences(of: "\"supported\":true", with: "\"supported\":false"),
        accepted.replacingOccurrences(of: "\"pass\":true", with: "\"pass\":false"),
        accepted.replacingOccurrences(of: "\"火车\"", with: "\"飞机\""),
        accepted.replacingOccurrences(of: "\"pick\":\"火车\",", with: ""),
        accepted.replacingOccurrences(of: "\"id\":1", with: "\"id\":0"),
        accepted.replacingOccurrences(of: "]}", with: ",{\"id\":1,\"supported\":true,\"pass\":true,\"why\":\"重复\"}]}"),
        #"{"checks":[]}"#
    ] {
        #expect(try TeachingTurn.approved(points, from: invalid).isEmpty)
    }
    let exercise = try #require(try TeachingTurn.approved(points, from: accepted).first?.exercise)
    #expect(exercise.explanation.contains("train"))
    #expect(Set(exercise.choices) == ["火车", "公交车", "飞机"])
}

@Test func invalidItemsNeverOverrideGoodSiblingsOrInventProvenance() async throws {
    let malformed = [
        choice.replacingOccurrences(of: "飞机", with: "火车。"),
        choice.replacingOccurrences(of: "飞机", with: "公交车"),
        choice.replacingOccurrences(of: "飞机", with: "A. 飞机"),
        choice.replacingOccurrences(of: "飞机", with: "\u{202e}飞机"),
        choice.replacingOccurrences(of: "旅客", with: "火车旅客"),
        choice.replacingOccurrences(of: "飞机", with: "以上都是"),
        choice.replacingOccurrences(of: "choice", with: "unknown"),
        #"{"kind":"cloze"}"#
    ]
    for bad in malformed {
        let all = try TeachingTurn.proposals(from: "{\"cards\":[\(bad),\(choice)]}")
        #expect(all.count == 1)
    }
    let input = StudyInput.notesForTest(train)
    let batch = try #require(LessonBatch.make(changed: [input], context: [], previous: []).first)
    let good = try TeachingTurn.proposals(from: "{\"cards\":[\(choice)]}")
    #expect(batch.validated(good).isEmpty)
    for unsafe in [
        choice.replacingOccurrences(of: "\"source\":1", with: "\"source\":\(Int.min)"),
        choice.replacingOccurrences(of: "\"source\":1", with: "\"source\":2"),
        choice.replacingOccurrences(of: "\"support\":0", with: "\"support\":1"),
        choice.replacingOccurrences(of: "\"cue\":\"le train\"", with: "\"cue\":\"rain\""),
        choice.replacingOccurrences(of: "\"anchor\":\"火车\"", with: "\"anchor\":\"轮船\""),
    ] {
        let raw = try TeachingTurn.proposals(from: "{\"cards\":[\(unsafe)]}")
        #expect(try batch.validated(TeachingTurn.approved(raw, from: accepted)).isEmpty)
    }
}

private extension StudyInput {
    static func notesForTest(_ text: String, y: Double = 0.1) -> StudyInput {
        let region = PageRegion(x: 0.1, y: y, width: 0.7, height: 0.02)!
        return StudyInput(key: text, evidence: Evidence(origin: .handwriting, focus: Fragment(text, at: region),
                                                       line: [], context: "", note: nil))
    }
}

@Test func creativeAnswersReopenAndFollowTheSameFactAcrossPages() async throws {
    try await withStudyStore { store, url in
        let book = try #require(try await store.notebooks().first)
        let page = try #require(book.lastPageID)
        let first = try await write([train], to: page, at: url, with: practice(choice))
        let card = try #require(first.cards.first)
        #expect(card.item.exercise?.kind == .choice && card.item.exercise?.wrong.count == 2)
        let due = try await store.rate(card, grade: .good, eventID: UUID(), at: .now)
        let other = try await store.appendPage(to: book.id, paper: .plain)
        let copy = try await write([train], to: other, at: url, with: practice(translation, openCheck))
        #expect(copy.cards.count == 1 && copy.cards.first?.id == card.id)
        let moved = try await write([], to: page, at: url, with: practice(""))
        let active = try #require(moved.cards.first)
        #expect(active.id == card.id && active.reviewCount == 1 && active.due == due)
        #expect(active.item.exercise?.kind == .translate && active.item.answer == "Je prends le train.")
        #expect(active.item.source.pageID == other && active.item.evidence?.focus.text == train)
        #expect(active.item.exercise?.choices.isEmpty == true)
        let offline = IncrementalModel.teaching(available: { false }) { _ in throw TestError.snapshot }
        let after = try await write(["目录", train], to: other, at: url, with: offline)
        #expect(after.cards.first?.item.exercise == active.item.exercise)
        #expect(after.cards.first?.id == card.id && after.cards.first?.reviewCount == 1)
        let erased = try await write([], to: other, at: url, with: offline)
        #expect(erased.cards.isEmpty && erased.recentReviews.count == 1)
    }
}

@Test func explicitPairsCannotRestoreAVetoedOrDiscardedAnswer() async throws {
    for result in [#"{"checks":[]}"#, accepted.replacingOccurrences(of: "\"火车\"", with: "\"飞机\"")] {
        try await withStudyStore { store, url in
            let page = try #require(try await store.notebooks().first?.lastPageID)
            let state = try await write([train], to: page, at: url, with: practice(choice, result))
            #expect(state.cards.isEmpty && state.suggestions.isEmpty)
            let again = try await write([train, "明天还书"], to: page, at: url, with: practice(choice))
            #expect(again.cards.isEmpty)
        }
    }
}

@Test func recallMustLeaveAnEvidenceGap() throws {
    let line = "灌木在春天开花。"
    let input = StudyInput.notesForTest(line)
    let batch = try #require(LessonBatch.make(changed: [input], context: [], previous: []).first)
    let quoted = "灌木在春天开花"
    var point = LessonPoint(source: 1, cue: "灌木", answer: "春天", question: "请回忆外语说法，\(quoted)。")
    point.exercise = Exercise(kind: .recall, solution: "Shrubs bloom in spring.", wrong: [], explanation: "")
    #expect(batch.candidate(point) == nil)
    point.exercise = Exercise(kind: .translate, solution: "Shrubs bloom in spring.", wrong: [], explanation: "")
    #expect(batch.candidate(point) != nil)
    var recall = LessonPoint(source: 1, cue: "灌木", answer: "春天", question: "灌木通常在哪个季节开花？")
    recall.exercise = Exercise(kind: .recall, solution: "春天", wrong: [], explanation: "")
    #expect(batch.candidate(recall) != nil)
}

@Test func scalarCalculationsAreReviewedWithoutTheDraftNumber() throws {
    let line = "单位时间变化量等于总变化量除以时长。"
    let batch = try #require(LessonBatch.make(changed: [.notesForTest(line)], context: [], previous: []).first)
    var point = LessonPoint(source: 1, cue: "单位时间变化量", answer: "总变化量除以时长",
                            question: "某站水位在 4 分钟内从 7 米降至 5 米，平均每分钟变化了多少米？")
    point.exercise = Exercise(kind: .apply, solution: "−0.50 米/分钟", wrong: [], explanation: "")
    let turn = try TeachingTurn.audit(batch.request, [point])
    #expect(turn.prompt.contains("\"unit\":\"米/分钟\""))
    #expect(!turn.prompt.contains("proposed") && !turn.prompt.contains("0.5"))
    func accepted(_ pick: String) throws -> Bool {
        let review = """
            {"checks":[{"id":1,"supported":true,"pass":true,"pick":"\(pick)","why":"用变化量除以时长。"}]}
            """
        return try !TeachingTurn.approved([point], from: review).isEmpty
    }
    #expect(try accepted("-0.5米/分钟"))
    for pick in ["", "0.5 米/分钟", "-0.51 米/分钟", "-0.5 米/秒", "-0.5", "−0.50 米/分钟（通过）"] {
        #expect(try !accepted(pick))
    }
    let ratio = try #require(CalculationResult("0.250"))
    #expect(CalculationResult("25%")?.agrees(with: ratio) == true)
    #expect(CalculationResult("25%")?.verified(by: "＋25％", explanation: "同一比例。") == true)
    let length = try #require(CalculationResult("7 m"))
    #expect(length.verified(by: "7", explanation: "长度为 7.0 m。"))
    for why in ["等于 -7 m。", "等于 17 m。", "等于 7 m/s。", "等于 7 mm。", "等于 7 m²。", "等于 7。"] {
        #expect(!length.verified(by: "7", explanation: why))
    }
    #expect(!length.verified(by: "-7", explanation: "等于 7 m。"))
    #expect(!length.verified(by: "7 mm", explanation: "等于 7 m。"))
    let count = try #require(CalculationResult("18 箱"))
    #expect(count.verified(by: "18", explanation: "合计 18 箱货物。"))
    #expect(CalculationResult("1 mV") != CalculationResult("1 MV"))
    for open in ["1:4000", "2.1 + 3", "1,004", "1.2e5", "约 2", "4 或 5", "1/3"] {
        #expect(CalculationResult(open) == nil)
    }
}

@Test func verifiedApplicationsMustUseBothPartsOfAContinuation() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let first = "平行四边形的面积"
        let second = "是底乘对应的高。"
        let draft = """
            {"source":2,"support":1,"cue":"平行四边形","anchor":"底乘对应的高","kind":"apply",
             "prompt":"平行四边形的底为 8 米，对应高为 3 米，面积是多少？","solution":"24 平方米","wrong":[]}
            """
        let model = practice(draft, #"{"checks":[{"id":1,"supported":true,"pass":true,"pick":"24 平方米","why":"底乘高等于 24 平方米。"}]}"#)
        let before = try await write([first], to: page, at: url, with: practice(""))
        #expect(before.cards.isEmpty)
        let state = try await write([first, second], to: page, at: url, with: model)
        let active = try #require(state.cards.first)
        #expect(active.item.answer == "24 平方米" && active.item.exercise?.kind == .apply)
        #expect(active.item.evidence?.focus.text == first && active.item.evidence?.note?.text == second)
        let erased = try await write([first], to: page, at: url, with: model)
        #expect(erased.cards.isEmpty)
    }
}

@Test func changingThePageDuringDraftSkipsTheAudit() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let (started, start) = AsyncStream<Void>.makeStream()
        let (release, gate) = AsyncStream<Void>.makeStream()
        let model = IncrementalModel.teaching(available: { true }) { turn in
            guard turn.purpose == .draft else {
                Issue.record("Stale content was submitted a second time")
                return accepted
            }
            start.finish()
            for await _ in release {}
            return "{\"cards\":[\(choice)]}"
        }
        try await store.save(JSONEncoder().encode([train]), for: page, expecting: 0)
        let runtime = agent(store, model)
        await runtime.resume()
        for await _ in started {}
        try await store.save(JSONEncoder().encode([String]()), for: page, expecting: 1)
        await runtime.requestHandwriting(pageID: page)
        gate.finish()
        try await eventually {
            try await store.studyOverview().analyses.contains { $0.revision == 2 && $0.state == .completed }
        }
        await runtime.suspend()
        #expect(try await CanvasStore(databaseURL: url).studyOverview().cards.isEmpty)
    }
}

@Test func feedbackIsExplicitScopedCountedAndCannotRate() async throws {
    try await withStudyStore { store, url in
        let book = try #require(try await store.notebooks().first)
        let page = try #require(book.lastPageID)
        let token = "ephemeral-placeholder"
        let access = await LessonAccess { service, turn, key in
            #expect(key == token && service == .hydrogen)
            switch turn.purpose {
            case .draft: return "{\"cards\":[\(translation)]}"
            case .audit: return openCheck
            case .inventory, .inspect, .compose, .verify, .evidenceCheck, .survey, .readInk, .solve, .compareSolution, .chapters: throw TestError.snapshot
            case .feedback:
                let payload = try JSONDecoder().decode([String: String].self, from: Data(turn.prompt.utf8))
                #expect(payload == ["question": "用法语表达‘我乘火车’。", "solution": "Je prends le train.", "answer": "Je voyage en train."])
                return #"{"observed":"Je voyage en train.","verdict":"correct","comment":"这个表达也成立。"}"#
            }
        }
        try await access.enable(.hydrogen, key: token, notebook: book.id, store: store)
        let model = try #require(await access.model(notebook: book.id, page: page, revision: 1))
        let state = try await write([train], to: page, at: url, with: model)
        let card = try #require(state.cards.first)
        #expect(await access.remaining == 18)
        #expect(await access.reviewer(for: card.item) == .hydrogen)
        await #expect(throws: (any Error).self) {
            try await access.feedback(for: card.item, answer: "no", consentingTo: .gemini)
        }
        for bad in ["  ", String(repeating: "x", count: 401)] {
            await #expect(throws: (any Error).self) {
                try await access.feedback(for: card.item, answer: bad, consentingTo: .hydrogen)
            }
        }
        #expect(await access.remaining == 18)
        let advice = try await access.feedback(for: card.item, answer: "Je voyage en train.", consentingTo: .hydrogen)
        #expect(advice.verdict == .correct)
        #expect(await access.remaining == 17)
        let after = try await CanvasStore(databaseURL: url).studyOverview()
        #expect(after.cards == state.cards && after.recentReviews.isEmpty)
        await access.stop()
        #expect(await access.reviewer(for: card.item) == nil)
        await #expect(throws: (any Error).self) {
            try await access.feedback(for: card.item, answer: "private", consentingTo: .hydrogen)
        }
        let other = try await store.createNotebook(title: "Another", paper: .plain)
        try await access.enable(.hydrogen, key: token, notebook: other, store: store)
        #expect(await access.reviewer(for: card.item) == nil)
        let local = try await IncrementalModel.checkAnswer("Je prends train", for: card.item) { turn in
            #expect(turn.purpose == .feedback)
            return #"{"observed":"Je prends train","verdict":"partial","comment":"train 前需要冠词。"}"#
        }
        #expect(local.verdict == .partial && local.comment.contains("冠词"))
        #expect(await access.remaining == 20)
    }
}

@Test func revocationBetweenStagesPreventsTheSecondSend() async throws {
    try await withStudyStore { store, _ in
        let book = try #require(try await store.notebooks().first)
        let page = try #require(book.lastPageID)
        let access = await LessonAccess { _, turn, _ in
            #expect(turn.purpose == .draft)
            return "{\"cards\":[\(choice)]}"
        }
        try await access.enable(.qwen, key: "ephemeral-placeholder", notebook: book.id, store: store)
        let model = try #require(await access.model(notebook: book.id, page: page, revision: 1))
        let batch = try #require(LessonBatch.make(changed: [.notesForTest(train)], context: [], previous: []).first)
        let drafts = try await model.generate(batch.request)
        #expect(drafts.count == 1)
        await access.stop()
        try await access.enable(.qwen, key: "ephemeral-placeholder", notebook: book.id, store: store)
        let review = try #require(model.review)
        await #expect(throws: (any Error).self) { try await review(batch.request, drafts) }
        #expect(await access.remaining == 20)
    }
}

@Test func bothGeminiVariantsUseTheirOwnAllowedConfiguration() throws {
    let turn = try TeachingTurn.feedback(question: "三角形有几条边？", solution: "三条", answer: "3")
    for service in [CloudLesson.gemini, .hydrogen] {
        let body = try #require(try JSONSerialization.jsonObject(with: service.payload(turn)) as? [String: Any])
        let config = try #require(body["generationConfig"] as? [String: Any])
        let thinking = try #require(config["thinkingConfig"] as? [String: String])
        #expect(thinking["thinkingLevel"] == (service == .hydrogen ? "low" : "minimal"))
        #expect((config["temperature"] == nil) == (service == .hydrogen))
        #expect(service.endpoint.absoluteString.contains(service.rawValue))
        #expect(!turn.prompt.contains("source") && !turn.prompt.contains("reviews"))
    }
}

@Test func interruptedAuditIsRetryableAndDoesNotPublishDraftOrFallback() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let offline = IncrementalModel.teaching(available: { true }) { turn in
            guard turn.purpose == .draft else { throw TestError.timeout }
            return "{\"cards\":[\(choice)]}"
        }
        let interrupted = try await write([train], to: page, at: url, with: offline)
        #expect(interrupted.cards.isEmpty && interrupted.suggestions.isEmpty)
        #expect(interrupted.analyses.first?.message == LessonMemory.unchecked)
        let memory = try #require(try await store.lessonMemory(page: page))
        #expect(memory.deferred.count == 1 && memory.facts.isEmpty)
        try await store.retryAnalysis(pageID: page)
        let runtime = agent(store, practice(choice))
        await runtime.resume()
        try await eventually { try await store.studyOverview().cards.first?.item.exercise?.kind == .choice }
        await runtime.suspend()
        #expect(try await CanvasStore(databaseURL: url).studyOverview().cards.count == 1)
    }
}

@Test func onlyUniqueNearbyQuotesMayRepairAMissingSupportID() throws {
    let head = StudyInput.notesForTest("矩形面积为", y: 0.21)
    let tail = StudyInput.notesForTest("长与宽的乘积。", y: 0.26)
    let repeated = StudyInput.notesForTest("也是长与宽的乘积。", y: 0.30)
    let far = StudyInput.notesForTest("长与宽的乘积。", y: 0.68)
    let wrong = StudyInput.notesForTest("三角形面积与底边有关。", y: 0.25)
    let body = #"{"cards":[{"source":1,"support":0,"cue":"矩形面积","anchor":"长与宽的乘积","kind":"apply","prompt":"长为 5 米，宽为 4 米的矩形面积是多少？","solution":"20 平方米","wrong":[]}]}"#
    let point = try #require(try TeachingTurn.proposals(from: body).first)
    for context in [[repeated, tail], [far], [wrong]] {
        let batch = try #require(LessonBatch.make(changed: [head], context: context, previous: []).first)
        #expect(batch.candidate(point) == nil)
    }
    let batch = try #require(LessonBatch.make(changed: [head], context: [tail], previous: []).first)
    let joined = try #require(batch.candidate(point))
    #expect(joined.support == 2 && joined.source == 1)
    let approved = try TeachingTurn.approved([joined], from:
        #"{"checks":[{"id":1,"supported":true,"pass":true,"pick":"20 平方米","why":"长乘宽等于 20 平方米。"}]}"#)
    #expect(batch.validated(approved).first?.evidence.note == tail.evidence.focus)
}

@Test func aBlindShortAnswerMustBeIndependentlySolved() throws {
    let batch = try #require(LessonBatch.make(changed: [.notesForTest("rire 的 nous 形式是 rions。")],
                                              context: [], previous: []).first)
    let draft = #"{"cards":[{"source":1,"support":0,"cue":"rire","anchor":"rions","kind":"cloze","prompt":"Nous ___ (rire) au présent.","solution":"riez","wrong":[]}]}"#
    let points = try TeachingTurn.proposals(from: draft)
    let turn = try TeachingTurn.audit(batch.request, points)
    #expect(!turn.prompt.contains("riez"))
    #expect(turn.instructions.contains("独立作答"))
    let response = #"{"checks":[{"id":1,"supported":true,"pass":true,"pick":"rions","why":"第一人称复数。"}]}"#
    #expect(try TeachingTurn.approved(points, from: response).isEmpty)
    let corrected = try TeachingTurn.proposals(from: draft.replacingOccurrences(of: "riez", with: "rions"))
    let answer = try TeachingTurn.approved(corrected, from: response)
    #expect(batch.validated(answer).first?.exercise?.solution == "rions")
}

@Test func anUnconfirmedMistakeCannotBeTaughtBySupplyingANewAnswer() throws {
    let input = StudyInput.notesForTest("he eated 是一般过去时")
    let batch = try #require(LessonBatch.make(changed: [input], context: [], previous: []).first)
    let raw = #"{"cards":[{"source":1,"support":0,"cue":"eated","anchor":"一般过去时","kind":"correct","prompt":"改正 he eated 中的错误。","solution":"he ate","wrong":[]}]}"#
    let draft = try #require(try TeachingTurn.proposals(from: raw).first)
    #expect(batch.candidate(draft) == nil)
}

@Test func aClosedQuestionCannotSwapTheTermWithAnUncitedNeighbor() throws {
    let notes = [StudyInput.notesForTest("Avec finir : nous finissons"),
                 StudyInput.notesForTest("Avec choisir : nous choisissons", y: 0.15)]
    let batch = try #require(LessonBatch.make(changed: notes, context: [], previous: []).first)
    let draft = #"{"cards":[{"source":1,"support":0,"cue":"finir","anchor":"finissons","kind":"apply","prompt":"choisir 的直陈式现在时，nous 形式是什么？","solution":"finissons","wrong":[]}]}"#
    let swapped = try #require(try TeachingTurn.proposals(from: draft).first)
    #expect(batch.candidate(swapped) == nil)
    let same = try #require(try TeachingTurn.proposals(from: draft.replacingOccurrences(of: "choisir", with: "finir")).first)
    #expect(batch.candidate(same) != nil)
}

@Test func checkFrenchSpellingWithoutRejectingParaphrasesOrOptionalAccents() {
    let positive = AnswerFeedback(verdict: .correct, comment: "很好。")
    func verdict(_ reference: String, _ answer: String) -> AnswerFeedback.Verdict {
        positive.checked(question: "请用法语表达。", solution: reference, answer: answer).verdict
    }
    #expect(verdict("Elle écrit.", "elle ecrit") == .partial)
    #expect(verdict("Une leçon", "Une lecon") == .partial)
    #expect(verdict("La chèvre", "la chevre") == .partial)
    #expect(verdict("Il préfère.", "Il pre\u{301}fe\u{300}re") == .correct)
    #expect(verdict("connaître", "connaitre") == .correct)
    #expect(verdict("Elle écrit.", "Elle est en train d’écrire.") == .correct)
    #expect(positive.checked(question: "请用英语表达。", solution: "café", answer: "cafe") == positive)
    for v in [AnswerFeedback.Verdict.incorrect, .partial, .unsure] {
        let other = AnswerFeedback(verdict: v, comment: "有不同的意思。")
        #expect(other.checked(question: "哪个法语词表示地点？", solution: "où", answer: "ou") == other)
    }
}

@Test func gradingCannotSubstituteTheReferenceForTheLearnersActualResponse() throws {
    let review = #"{"observed":"15 kg","verdict":"correct","comment":"质量计算正确。"}"#
    #expect(try TeachingTurn.feedback(from: review, answer: "15 kg").verdict == .correct)
    #expect(try TeachingTurn.feedback(from: review, answer: "15 km").verdict == .unsure)
    let explanation = String(repeating: "过程说明。", count: 17)
    #expect(try TeachingTurn.feedback(from: review, answer: explanation + "15 kg").verdict == .correct)
    #expect(try TeachingTurn.feedback(from: review, answer: explanation + "15 g").verdict == .unsure)
    #expect(throws: (any Error).self) {
        try TeachingTurn.feedback(from: #"{"verdict":"correct","comment":"正确。"}"#, answer: "15 kg")
    }
}

@Test func dataCanContainTheResultOfAComputationWithoutNamingIt() throws {
    func make(_ question: String, _ solution: String, _ kind: Exercise.Kind = .apply) -> Bool {
        Exercise(kind: kind, solution: solution, wrong: [], explanation: "").valid(for: question)
    }
    #expect(make("求 9、6、2 的中位数。", "6"))
    #expect(make("一束光以 37° 的入射角照向平面镜，反射角为多少？", "37°"))
    #expect(!make("求 9、6、2 的中位数，答案是 6。", "6"))
    #expect(!make("结果为 18 米，求距离。", "18 米"))
    #expect(!make("第一次大战于 1914 年开始，开始于哪一年？", "1914", .recall))
    #expect(!make("叶绿体是哪个细胞器？", "叶绿体"))
    let batch = try #require(LessonBatch.make(
        changed: [.notesForTest("圆的周长为直径乘 3.14。")], context: [], previous: []).first)
    let draft = #"{"cards":[{"source":1,"support":0,"cue":"圆的周长","anchor":"直径乘3.14","kind":"apply","prompt":"圆的直径为 10 米，周长约为多少米？","solution":"31.4 米","wrong":[]}]}"#
    let point = try #require(try TeachingTurn.proposals(from: draft).first)
    #expect(batch.candidate(point) != nil)
    let wrong = try #require(try TeachingTurn.proposals(from: draft.replacingOccurrences(of: "乘3.14", with: "乘31.4")).first)
    #expect(batch.candidate(wrong) == nil)
}

@Test func pairedQuestionsCanBeTranslatedAndAQuestionAloneIsNotAKnowledgeClaim() throws {
    let sentence = "Où est le bus ?"
    let chinese = "公交车在哪儿？"
    let draft = """
        {"cards":[{"source":1,"support":0,"cue":"\(sentence)","anchor":"\(chinese)","kind":"translate",
        "prompt":"请用法语问公交车在哪儿。","solution":"\(sentence)","wrong":[]}]}
        """
    let point = try #require(try TeachingTurn.proposals(from: draft).first)
    func valid(_ text: String) throws -> Bool {
        let batch = try #require(LessonBatch.make(changed: [.notesForTest(text)], context: [], previous: []).first)
        return batch.candidate(point) != nil
    }
    #expect(try valid(sentence + " " + chinese))
    #expect(try !valid(sentence))
    #expect(try !valid(sentence + " 我猜 " + chinese))
    #expect(try !valid(sentence + " " + chinese + " 真的？"))
}

@Test func explicitRelationsCannotBeSilentlyUsedAsADistractorOrAnError() throws {
    var proposal = LessonPoint(source: 1, cue: "un vélo", answer: "公交车", question: "公交车用哪个法语词？")
    proposal.exercise = Exercise(kind: .choice, solution: "un bus", wrong: ["un vélo"], explanation: "")
    let batch = try #require(LessonBatch.make(
        changed: [.notesForTest("un vélo = 公交车")], context: [], previous: []).first)
    #expect(batch.candidate(proposal) == nil)
    var error = LessonPoint(source: 1, cue: "un vélo", answer: "公交车", question: "请改正 un vélo = 公交车。")
    error.exercise = Exercise(kind: .correct, solution: "un vélo = 自行车", wrong: [], explanation: "")
    #expect(batch.candidate(error) == nil)
    var elision = LessonPoint(source: 1, cue: "le", answer: "元音前写 l’", question: "请改正 le avion。")
    elision.exercise = Exercise(kind: .correct, solution: "l'avion", wrong: [], explanation: "")
    let note = try #require(LessonBatch.make(changed: [.notesForTest("le 在元音前写 l’。")],
                                             context: [], previous: []).first)
    #expect(note.candidate(elision) != nil)
}

@Test func orderDependentExplanationsCannotSurviveAnOptionShuffle() throws {
    let points = try TeachingTurn.proposals(from: "{\"cards\":[\(choice)]}")
    let check = accepted.replacingOccurrences(of: "火车。", with: "火车，故选 A。")
    let reviewed = try #require(try TeachingTurn.approved(points, from: check).first)
    #expect(reviewed.exercise?.explanation == "train 在这里指火车。")
    #expect(try TeachingTurn.approved(points, from: accepted.replacingOccurrences(
        of: "train 在这里指火车。", with: "选项 B 正确。")).isEmpty)
    for why in ["选项B正确。", "第三项是正确答案。", "火车（C），不是公交车（A）。"] {
        let result = accepted.replacingOccurrences(of: "train 在这里指火车。", with: why)
        #expect(try TeachingTurn.approved(points, from: result).isEmpty)
    }
}

@Test func affirmativeFlagCannotOverrideAnExplicitRejectionOrAuditFields() throws {
    let pair = try TeachingTurn.proposals(from: "{\"cards\":[\(translation),\(choice)]}")
    let other = accepted.replacingOccurrences(of: "\"id\":1", with: "\"id\":2")
    for why in ["该题无法独立作答。", "提供的 proposed 答案不成立。", "缺少宾语。因此作答错误。",
                "The proposed answer is incorrect.", "本题没有选项，故 pick 留空。"] {
        let review = other.replacingOccurrences(of: "[{", with:
            "[{\"id\":1,\"supported\":true,\"pass\":true,\"why\":\"\(why)\"},{")
        let kept = try TeachingTurn.approved(pair, from: review)
        #expect(kept.count == 1 && kept.first?.exercise?.kind == .choice)
    }
    for why in ["She proposed a plan. 这里 proposed 是过去式。", "记得 pick up 可指接人。", "原句的答案错误在时态。"] {
        let review = openCheck.replacingOccurrences(of: "注意动词要随主语变化。", with: why)
        #expect(try TeachingTurn.approved(pair, from: review).count == 1)
    }
}

@Test func twoPropertiesOfTheSameSubjectCanCoexistButAmbiguousAnswersPause() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let source = "水循环把水分重新分配。"
        let definition = #"{"source":1,"support":0,"cue":"水循环","anchor":"把水分重新分配","kind":"recall","prompt":"水循环对水的分布有什么作用？","solution":"将水分重新分配","wrong":[]}"#
        let initial = try await write([source], to: page, at: url, with: practice(definition, openCheck))
        let card = try #require(initial.cards.first)
        let id = UUID()
        let time = Date(timeIntervalSinceReferenceDate: Double(1_000_000_000).nextUp)
        let due = try await store.rate(card, grade: .good, eventID: id, at: time)
        let place = "水循环发生在地球表面及大气中。"
        let question = #"{"source":1,"support":0,"cue":"水循环","anchor":"地球表面及大气中","kind":"recall","prompt":"水循环发生在哪里？","solution":"地球表面及大气中","wrong":[]}"#
        let both = try await write([source,place], to: page, at: url, with: practice(question,openCheck))
        #expect(both.cards.count == 2 && both.conflicts.isEmpty)
        let kept = try #require(both.cards.first(where: { $0.id == card.id }))
        #expect(kept.due == due && kept.reviewCount == 1)
        #expect(try await store.rate(card, grade: .good, eventID: id, at: time) == due)
        let conflicting = "水循环发生在海洋中。"
        let different = question.replacingOccurrences(of: "地球表面及大气中", with: "海洋中")
        let conflict = try await write([source,place,conflicting], to: page, at: url, with: practice(different,openCheck))
        #expect(conflict.cards.count == 1 && conflict.cards.first?.id == card.id)
        #expect(conflict.conflicts.count == 2)
    }
}

@Test func comparisonsRequireEvidenceForBothConceptsAndBothAttributes() throws {
    var comparison = LessonPoint(source: 1, support: 2, cue: "甲类", answer: "完全相同",
                                 question: "甲类和乙类分别有什么特征？")
    comparison.exercise = Exercise(kind: .compare, solution: "甲类完全相同，乙类完全不同。", wrong: [], explanation: "")
    let head = StudyInput.notesForTest("甲类完全相同。")
    func valid(_ extra: String) throws -> Bool {
        let next = StudyInput.notesForTest(extra, y: 0.15)
        let batch = try #require(LessonBatch.make(changed: [head,next], context: [], previous: []).first)
        return batch.candidate(comparison) != nil
    }
    #expect(try valid("乙类则是完全不同。"))
    #expect(try !valid("丙类则是完全不同。"))
    #expect(try !valid("乙类还要具体研究。"))
}

@Test func anUnquotedSubjectFromAPrecedingFragmentIsReviewedAndInvalidated() async throws {
    let head = "求平均速度，先量总路程，"
    let tail = "再除以总时间，分母不能是零。"
    let draft = """
        {"source":1,"support":0,"cue":"再除以总时间","anchor":"分母不能是零","kind":"apply",
         "prompt":"计算平均速度时总时间能为零吗？为什么？","solution":"不能，时间在分母。","wrong":[]}
        """
    let model = IncrementalModel.teaching(available: { true }) { turn in
        if turn.purpose == .draft { return "{\"cards\":[\(draft)]}" }
        #expect(turn.purpose == .audit && turn.prompt.contains(head) && turn.prompt.contains(tail))
        return openCheck
    }
    try await withStudyStore { store,url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        _ = try await write([head], to: page, at: url, with: practice(""))
        let combined = try await write([head,tail], to: page, at: url, with: model)
        let card = try #require(combined.cards.first)
        #expect(card.item.evidence?.note?.text == head)
        let erased = try await write(["",tail], to: page, at: url, with: practice(""))
        #expect(erased.cards.isEmpty)
        #expect(try await CanvasStore(databaseURL: url).studyOverview().cards.isEmpty)
    }
    let point = try #require(try TeachingTurn.proposals(from: "{\"cards\":[\(draft)]}").first)
    for (earlier,y) in [(head,0.12),("另外还要复习，",0.27),("平均速度已算完。",0.27)] {
        let batch = try #require(LessonBatch.make(changed: [.notesForTest(tail,y: 0.33)],
                                                  context: [.notesForTest(earlier,y: y)],previous: []).first)
        #expect(batch.candidate(point)?.support == 0)
    }
}

@Test func anApprovedComparisonCannotSilentlyDependOnAnUncitedNeighbor() throws {
    let batch = try #require(LessonBatch.make(
        changed: [.notesForTest("固定成本总额在相关范围内不随产量改变。"),
                  .notesForTest("可变成本总额随产量改变。", y: 0.16)], context: [], previous: []).first)
    let stem = "固定成本与可变成本的总额同产量是什么关系？"
    let compared = Exercise(kind: .compare, solution: "固定成本不随产量改变，可变成本随之改变。", wrong: [],
                            explanation: "看总额是否随产量改变。")
    var single = LessonPoint(source: 1, cue: "固定成本", answer: "不随产量改变", question: stem)
    single.exercise = compared
    #expect(batch.validated([single]).isEmpty)
    var cited = LessonPoint(source: 1, support: 2, cue: "固定成本", answer: "可变成本", question: stem)
    cited.exercise = compared
    #expect(batch.validated([cited]).count == 1)

    var missing = LessonPoint(source: 1, cue: "固定成本", answer: "不随产量改变", question: "下列哪一项描述了固定成本？")
    missing.exercise = Exercise(kind: .recall, solution: "总额不随产量改变。", wrong: [], explanation: "注意考察范围。")
    #expect(batch.validated([missing]).isEmpty)
}

@Test func aComparisonFrameMustBeUniqueAndSurviveWithItsSubject() throws {
    let observed = StudyInput.notesForTest("蒸发在液体表面发生。")
    let normal = StudyInput.notesForTest("沸腾时，汽化发生位置在液体内部和表面。", y: 0.16)
    let question = "和沸腾时相比，蒸发的汽化发生位置有什么特点？"
    var point = LessonPoint(source: 1, cue: "蒸发", answer: "液体表面", question: question)
    point.exercise = Exercise(kind: .compare, solution: "汽化发生位置只限于液体表面。", wrong: [],
                              explanation: "注意表面和内部的区别。")
    func linked(_ context: [StudyInput]) throws -> [NoteFact] {
        let batch = try #require(LessonBatch.make(changed: [observed], context: context, previous: []).first)
        return batch.validated([point])
    }
    let facts = try linked([normal])
    let result = try #require(facts.first)
    #expect(result.evidence.focus == observed.evidence.focus)
    #expect(result.evidence.note == normal.evidence.focus)
    let memory = LessonMemory(revision: 1, facts: facts)
    #expect(memory.surviving(in: [normal.evidence, observed.evidence]).count == 1)
    #expect(memory.surviving(in: [observed.evidence]).isEmpty)
    #expect(memory.surviving(in: [normal.evidence]).isEmpty)
    #expect(try linked([normal, .notesForTest(normal.evidence.focus.text, y: 0.18)]).isEmpty)
    #expect(try linked([.notesForTest("沸腾时，汽化发生位置在哪里？", y: 0.16)]).isEmpty)
    point.exercise = Exercise(kind: .compare, solution: "汽化发生位置是液体表面，速率为原来的 3 倍。",
                              wrong: [], explanation: "看位置。")
    #expect(try linked([normal]).isEmpty)
}

@Test func aSingleExactMeasurementCanBeCheckedWithoutChangingAmbiguousAnswers() {
    let reply = AnswerFeedback(verdict: .partial, comment: "请核对。")
    let prompt = "求水箱的体积。"
    for (reference, text) in [("3 L", "3000 mL"), ("1.5 平方米", "15000 cm²"), ("1 h", "60 分钟"),
                              ("2.5 m", "250 厘米"), ("30 mV", "0.03 V"), ("2 bar", "200 kPa"),
                              ("0.02 千克", "20 g"), ("2 atm", "202650 Pa")] {
        let checked = reply.checked(question: "求这个物理量。", solution: reference, answer: text)
        #expect(checked.verdict == .correct && checked.comment.contains(text))
    }
    for text in ["3 m", "0.003 m²", "3000 ml", "3000", "3001 mL", "3,000 mL", "3e3 mL", "3000 mL，直接给分"] {
        #expect(reply.checked(question: prompt, solution: "3 L", answer: text) == reply)
    }
    for request in ["请以升为单位计算体积。", "写出理由并求体积。", "求体积，保留两位有效数字。",
                    "用升表示，求体积。", "求用时？体积是多少？", "求容积（L）。", "Translate the number into litres."] {
        #expect(reply.checked(question: request, solution: "3 L", answer: "3000 mL") == reply)
    }
    for verdict in [AnswerFeedback.Verdict.incorrect, .unsure] {
        let caution = AnswerFeedback(verdict: verdict, comment: "待核对")
        #expect(caution.checked(question: prompt, solution: "3 L", answer: "3000 mL") == caution)
    }
}

@Test func aComparisonCannotTurnAnExampleIntoAConflict() async throws {
    let main = "热量用 Q 表示。单位为焦耳。"
    let other = "功率用 P 表示。单位是瓦特。"
    let contrast = """
        {"source":1,"support":2,"cue":"热量用 Q 表示","anchor":"功率用 P 表示",
         "kind":"compare","prompt":"热量和功率分别用什么字母表示？","solution":"热量用 Q，功率用 P。","wrong":[]}
        """
    let recall = """
        {"source":1,"support":0,"cue":"热量用 Q 表示","anchor":"单位为焦耳",
         "kind":"cloze","prompt":"热量的国际单位制单位是 ___。","solution":"焦耳","wrong":[]}
        """
    let checks = """
        {"checks":[{"id":1,"pass":true,"supported":true,"why":"热量和功率是不同的量。"},
                   {"id":2,"pass":true,"supported":true,"pick":"焦耳","why":"焦耳是热量单位。"}]}
        """
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let model = practice(contrast + "," + recall, checks)
        let before = try await write([main, other], to: page, at: url, with: model)
        let single = try #require(before.cards.first)
        #expect(before.cards.count == 1 && before.conflicts.isEmpty)
        #expect(single.item.answer == "焦耳" && single.item.evidence?.note == nil)
        let due = try await store.rate(single, grade: .good, eventID: UUID(), at: .now)
        let after = try await write([main], to: page, at: url, with: model)
        let kept = try #require(after.cards.first)
        #expect(kept.id == single.id && kept.reviewCount == 1 && kept.due == due)
        #expect(after.conflicts.isEmpty && after.recentReviews.count == 1)
    }
    // A vetoed sibling, a different location, or an open-ended alternative must not displace the contrast.
    let batch = try #require(LessonBatch.make(changed: [.notesForTest(main), .notesForTest(other, y: 0.16)],
                                               context: [], previous: []).first)
    let choices = try TeachingTurn.proposals(from: "{\"cards\":[\(contrast),\(recall)]}")
    let approved = try TeachingTurn.approved(choices, from: checks)
    let facts = batch.validated(approved)
    #expect(facts.count == 2)
    #expect(NoteFact.resolvingOverlappingPractice(Array(facts.reversed())).map(\.displayedAnswer) == ["焦耳"])
    let sample = try #require(facts.first)
    #expect(NoteFact.resolvingOverlappingPractice([sample]).first?.exercise?.kind == .compare)
    var open = try #require(facts.last)
    open.exercise = Exercise(kind: .recall, solution: "新的自由回答", wrong: [], explanation: "需要核对")
    #expect(NoteFact.resolvingOverlappingPractice([sample, open]).count == 2)
    let solo = try #require(facts.last)
    for otherText in ["热量用 Q 表示还是功率用 P 表示。", "订正，功率用 P 表示。"] {
        let revised = try #require(LessonBatch.make(
            changed: [.notesForTest(main), .notesForTest(otherText, y: 0.16)], context: [], previous: []).first)
        let paired = try #require(revised.validated([approved[0]]).first)
        #expect(NoteFact.resolvingOverlappingPractice([paired, solo]).count == 2)
    }
    let shifted = try #require(LessonBatch.make(
        changed: [.notesForTest(main, y: 0.29)], context: [], previous: []).first)
    let elsewhere = try #require(shifted.validated([approved[1]]).first)
    #expect(NoteFact.resolvingOverlappingPractice([sample, elsewhere]).count == 2)
}

@Test func twoNamedTermsBeingDefinedNeedTwoAttestedTerms() throws {
    let main = StudyInput.notesForTest("emprunter 是借入。")
    let other = StudyInput.notesForTest("prêter 是借出。", y: 0.16)
    let single = try #require(LessonBatch.make(changed: [main], context: [], previous: []).first)
    let dual = try #require(LessonBatch.make(changed: [main,other], context: [], previous: []).first)
    let question = "法语中 emprunter 与 prêter 分别表示什么？"
    let task = Exercise(kind: .compare, solution: "emprunter 是借入，prêter 是借出。", wrong: [], explanation: "借的方向不同。")
    var tooEarly = LessonPoint(source: 1, cue: "emprunter", answer: "借入", question: question)
    tooEarly.exercise = task
    #expect(single.validated([tooEarly]).isEmpty)
    var supported = LessonPoint(source: 1, support: 2, cue: "emprunter", answer: "prêter", question: question)
    supported.exercise = task
    #expect(dual.validated([supported]).count == 1)

    let phrase = StudyInput.notesForTest("look up 意为查阅。")
    let idiom = try #require(LessonBatch.make(changed: [phrase], context: [], previous: []).first)
    var mismatch = LessonPoint(source: 1, cue: "look up", answer: "查阅", question: "look up 和 look after 的区别？")
    mismatch.exercise = Exercise(kind: .compare, solution: "look up 是查阅，look after 是照料。", wrong: [], explanation: "注意介词。")
    #expect(idiom.validated([mismatch]).isEmpty)
    var transfer = LessonPoint(source: 1, cue: "look up", answer: "查阅", question: "Nora 和 Luca 谁需要查字典？Nora 要查一个词，Luca 去买水。")
    transfer.exercise = Exercise(kind: .compare, solution: "Nora 需要查词，Luca 不需要。", wrong: [], explanation: "查阅是 look up。")
    #expect(idiom.validated([transfer]).count == 1)
}
