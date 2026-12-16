import Foundation
import Testing

@testable import EncreCore

private func region(_ x: Double, _ y: Double, _ w: Double = 0.08, _ h: Double = 0.02) -> PageRegion {
    PageRegion(x: x, y: y, width: w, height: h)!
}
private let pageLayout = PrintLayout(
    words: [
        Fragment("Weather", at: region(0.11, 0.34, 0.14, 0.034)),
        Fragment("Bright", at: region(0.11, 0.4)),
        Fragment("morning", at: region(0.2, 0.4)),
        Fragment("Exercise", at: region(0.56, 0.4)),
        Fragment("morning", at: region(0.65, 0.4)),
        Fragment("tomorrow", at: region(0.11, 0.43)),
    ], scanned: true)
private func mark(_ kind: InkStroke.Mark, _ rect: PageRegion) -> InkStroke {
    InkStroke(id: UUID(), region: rect, geometry: Data([4]), mark: kind)
}

private func note(_ text: String = "matin", x: Double = 0.32) -> RecognizedLine {
    RecognizedLine(
        line: InkLine(indices: [0], region: region(x, 0.4), signature: Data(text.utf8)), text: text)
}

@Test func sameColumnMergesOverlappingMarksAndTiesNoteToOneRun() throws {
    let grouping = MarkGrouping(pageLayout)
    let marks = [
        mark(.circle, region(0.19, 0.39, 0.1, 0.04)), mark(.underline, region(0.202, 0.421, 0.075, 0.003)),
        mark(.highlight, region(0.2, 0.40)),
    ]
    for stroke in marks {
        let single = try #require(grouping.inputs(marks: [stroke], notes: []).first)
        #expect(single.evidence.focus.text == "morning")
        #expect(single.draft(nil).question == "Bright ＿＿＿")
    }
    let results = grouping.inputs(marks: marks, notes: [note(), note("far", x: 0.65)])
    #expect(results.count == 1)
    let first = try #require(results.first)
    #expect(first.evidence.excerpt == "Bright morning")
    #expect(first.evidence.context == "Weather")
    #expect(first.evidence.note?.text == "matin")
    #expect(first.draft(nil).method == .pairing)
    #expect(first.draft(nil).answer == "matin")
    #expect(grouping.inputs(marks: [], notes: [note()]).isEmpty)
    let separate = grouping.inputs(marks: marks + [mark(.highlight, region(0.65, 0.4))], notes: [])
    #expect(separate.count == 2)
    #expect(separate[0].key != separate[1].key)
    #expect(separate[1].evidence.excerpt == "Exercise morning")
}

@Test func modelMustQuoteTheMarkedSourceAndGiveAnExtractiveAnswer() throws {
    let input = try #require(
        MarkGrouping(pageLayout).inputs(marks: [mark(.highlight, region(0.2, 0.4))], notes: []).first)
    for (quote, answer) in [
        ("wrong", "morning"), ("Bright morning", "invented"), ("Bright", "Bright"), ("", ""),
    ] {
        #expect(
            input.draft(ModelProposal(question: "Recall?", answer: answer, quote: quote)).method == .cloze)
    }
    #expect(
        input.draft(ModelProposal(question: "Recall?", answer: "morning", quote: "Bright morning")).method
            == .device)
    let ordinary = try #require(StudyInput.notes([note("theta = angle")]).first)
    #expect(ordinary.draft(nil).answer == "angle")
}

@Test func printedFallbackFollowsTheMarkedOccurrenceAndPreservesTheFullCitation() throws {
    let words = ["🌊", "Waves", "in", "winter.", "Birds", "in", "spring.", "Later"]
    let fragments = words.enumerated().map { index, text in
        Fragment(text, at: region(0.06 + 0.1 * Double(index), 0.5))
    }
    for scanned in [false, true] {
        let grouping = MarkGrouping(PrintLayout(words: fragments, scanned: scanned))
        let first = try #require(grouping.inputs(marks: [mark(.highlight, fragments[2].region)], notes: []).first)
        let second = try #require(grouping.inputs(marks: [mark(.highlight, fragments[5].region)], notes: []).first)
        #expect(first.draft(nil).question == "🌊 Waves ＿＿＿ winter.")
        #expect(second.draft(nil).question == "Birds ＿＿＿ spring.")
        #expect(first.draft(nil).answer == "in" && second.draft(nil).answer == "in")
        #expect(first.evidence.excerpt == words.joined(separator: " "))
        #expect(first.evidence.excerpt == second.evidence.excerpt && first.key != second.key)
        let proposal = ModelProposal(question: "Which preposition?", answer: "in", quote: "Birds in spring.")
        #expect(second.draft(proposal).question == proposal.question)
    }
}

@Test func printedClozeRetainsMultiwordMarksAndDecimalNumbers() throws {
    let words = ["Stir", "well.", "Add", "3.5", "grams", "of", "salt.", "Wait"]
    let fragments = words.enumerated().map { i, text in
        Fragment(text, at: region(0.06 + 0.1 * Double(i), 0.5))
    }
    let grouping = MarkGrouping(PrintLayout(words: fragments, scanned: false))
    let box = fragments[3].region.together(fragments[4].region)
    let selected = try #require(grouping.inputs(marks: [mark(.highlight, box)], notes: []).first)
    #expect(selected.draft(nil).question == "Add ＿＿＿ of salt.")
    #expect(selected.draft(nil).answer == "3.5 grams")
    let single = try #require(grouping.inputs(marks: [mark(.highlight, fragments[4].region)], notes: []).first)
    #expect(single.draft(nil).question == "Add 3.5 ＿＿＿ of salt.")
}

@Test func migrationFrom04RetainsQuestionIDsOriginalInkAndScoredEvents() async throws {
    try await withStudyStore { store, url in
        let sample = try await completeSample(store)
        try await store.decide(sample[0], as: .accepted, at: baseline)
        try await store.decide(sample[1], as: .dismissed)
        let card = try #require(try await store.studyOverview().cards.first)
        let event = UUID()
        let due = try await store.rate(card, grade: .easy, eventID: event, at: baseline)
        let before = try await store.studyOverview()
        try await store.restoreLegacyStudySchema()
        let db = try Connection(url: url)
        #expect(
            try db.query("PRAGMA foreign_key_list(study_questions)") { SQLRow($0).text(2) } == [
                "sample_pages"
            ])
        let migrated = CanvasStore(databaseURL: url)
        #expect(try await migrated.studyOverview() == before)
        #expect(try await migrated.rate(card, grade: .easy, eventID: event, at: baseline) == due)
        #expect(try await migrated.drawing(for: sample[0].source.pageID).data == Data([1, 2]))
        #expect(try db.query("PRAGMA foreign_key_list(study_questions)") { SQLRow($0).text(2) } == ["pages"])
        #expect(try db.query("PRAGMA foreign_key_check") { _ in 1 }.isEmpty)
    }
}

private func studyJob(_ store: CanvasStore) async throws -> AnalysisJob {
    guard case .run(let job) = try await store.nextAnalysis(at: baseline, settle: 0, queue: .learning("test"))
    else {
        throw TestError.noJob
    }
    return job
}

@Test func lateLearningCannotPublishOrScoreAndUndoPreservesTheEditedCard() async throws {
    try await withStudyStore { store, url in
        let bytes = Data([0, 12, 99, 1])
        let book = try await store.importPDF(title: "Geometry", original: bytes, pageCount: 3)
        let pages = try await store.pages(in: book)
        #expect(pages.map(\.pdfIndex) == [0, 1, 2])
        let page = pages[1].id
        #expect(try await CanvasStore(databaseURL: url).pdfOriginal(page: page) == bytes)
        if case .idle = try await store.nextAnalysis(at: baseline, settle: 0, queue: .learning("test")) {
        } else {
            Issue.record("An unmarked book was enqueued")
        }
        let input = try #require(
            MarkGrouping(pageLayout).inputs(marks: [mark(.circle, region(0.2, 0.4))], notes: []).first)
        try await store.save(Data([1]), for: page, expecting: 0)
        let stale = try await studyJob(store)
        try await store.save(Data([2]), for: page, expecting: 1)
        #expect(
            try await !store.finishLearning(stale, unchanged: [], drafts: [input.draft(nil)], at: baseline))
        let job = try await studyJob(store)
        #expect(try await store.finishLearning(job, unchanged: [], drafts: [input.draft(nil)], at: baseline))
        #expect(try await !store.finishLearning(job, unchanged: [], drafts: [], at: baseline))
        let candidate = try #require(try await store.studyOverview().suggestions.first)
        #expect(candidate.source.pageNumber == 2)
        try await store.edit(candidate, question: "Edited", answer: "new", focus: input.evidence.line.first)
        await #expect(throws: StudyError.outdated) { try await store.decide(candidate, as: .accepted) }
        let edited = try #require(try await store.studyOverview().suggestions.first)
        #expect(edited.source.region == input.evidence.line.first?.region)
        try await store.decide(edited, as: .accepted, at: baseline)
        let card = try #require(try await store.studyOverview().cards.first)
        try await store.rate(card, grade: .again, eventID: UUID(), at: baseline)
        try await store.save(Data([3]), for: page, expecting: 2)
        let extra = try await studyJob(store)
        try await store.finishLearning(extra, unchanged: [input.key], drafts: [], at: baseline)
        let valid = try #require(try await store.studyOverview().cards.first)
        #expect(!valid.needsConfirmation && valid.item.question == "Edited")
        try await store.save(Data([4]), for: page, expecting: 3)
        let erased = try await studyJob(store)
        try await store.finishLearning(erased, unchanged: [], drafts: [], at: baseline)
        let changed = try #require(try await store.studyOverview().cards.first)
        #expect(changed.needsConfirmation && changed.reviewCount == 1)
        await #expect(throws: StudyError.notReady) {
            try await store.rate(
                changed, grade: .again, eventID: UUID(), at: changed.due.addingTimeInterval(1))
        }
        try await store.save(Data([3]), for: page, expecting: 4)
        let undo = try await studyJob(store)
        try await store.finishLearning(undo, unchanged: [input.key], drafts: [], at: baseline)
        let after = try await CanvasStore(databaseURL: url).studyOverview()
        #expect(after.suggestions.isEmpty && after.cards.count == 1)
        #expect(after.cards[0].id == edited.id && !after.cards[0].needsConfirmation)
        #expect(after.recentReviews.count == 1)
    }
}

private actor Counts {
    var parsed = 0
    var proposed = 0
    func read() -> PrintLayout {
        parsed += 1
        return pageLayout
    }
    func propose() throws -> ModelProposal? {
        proposed += 1
        throw TestError.snapshot
    }
}

@Test func agentCachesOnlyMarkedPagesAndReusesUnchangedEvidenceAfterRelaunch() async throws {
    try await withStudyStore { store, url in
        let counters = Counts()
        let engine = LearningEngine(
            parser: 1,
            geometry: { data in
                let stroke = mark(.highlight, region(data[0] == 3 ? 0.65 : 0.2, 0.4))
                return HandwritingPage(strokes: data[0] == 0 ? [] : [stroke]) { _ in nil }
            },
            read: { _, i in
                #expect(i == 1)
                return await counters.read()
            }, propose: { _ in try await counters.propose() })
        let book = try await store.importPDF(title: "Course", original: Data([1]), pageCount: 6)
        let page = try await store.pages(in: book)[1].id
        for rev in 0...3 {
            try await store.save(Data([UInt8(rev)]), for: page, expecting: Int64(rev))
            let reopened = CanvasStore(databaseURL: url)
            let runtime = AgentRuntime(
                store: reopened, settle: 0, render: mask, extract: LocalSample.extract, learning: engine)
            await runtime.resume()
            await runtime.wake()
            try await eventually {
                let task = try await reopened.studyOverview().analyses.first
                return task?.state == .completed && task?.revision == Int64(rev + 1)
            }
            await runtime.suspend()
            let suggestions = try await reopened.studyOverview().suggestions
            #expect(suggestions.count == (rev == 0 ? 0 : 1))
            #expect(await counters.parsed == (rev == 0 ? 0 : 1))
            #expect(await counters.proposed == [0, 1, 1, 2][rev])
            if rev == 3 { #expect(suggestions.first?.source.region.x == 0.65) }
        }
    }
}

@Test func bilingualPairsKeepTheirOwnDefinitionAndNeverCrossTheCentralGutter() throws {
    let layout = PrintLayout(
        words: [
            Fragment("blue", at: region(0.17, 0.32, 0.06)),
            Fragment("蓝色", at: region(0.29, 0.32, 0.06)),
            Fragment("green", at: region(0.56, 0.32, 0.06)),
            Fragment("绿色", at: region(0.68, 0.32, 0.06)),
        ], scanned: false)
    let outputs = MarkGrouping(layout).inputs(
        marks: [mark(.circle, region(0.165, 0.32)), mark(.highlight, region(0.55, 0.32))], notes: [])
    #expect(outputs.map(\.evidence.excerpt) == ["blue 蓝色", "green 绿色"])
    #expect(outputs.map { $0.draft(nil).answer } == ["blue", "green"])
}

@Test func explicitCrossPageLinkRevalidatesOnlyTheReferencedLineAndBlocksObsoleteRating() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "Textbook", original: Data([9]), pageCount: 2)
        let page = try #require(try await store.pages(in: book).first?.id)
        try await store.save(Data([2]), for: page, expecting: 0)
        let first = try await studyJob(store)
        let input = try #require(
            MarkGrouping(pageLayout).inputs(marks: [mark(.circle, region(0.2, 0.4))], notes: []).first)
        try await store.finishLearning(first, unchanged: [], drafts: [input.draft(nil)], at: baseline)
        let other = try await store.createNotebook(title: "Notes", paper: .plain)
        let personal = try #require(try await store.pages(in: other).first?.id)
        let queue = AnalysisQueue.handwriting("mock")
        func index(_ revision: Int64, adding: [RecognizedLine], removing: [Int64]) async throws {
            try await store.save(Data([4]), for: personal, expecting: revision)
            let step = try await store.nextAnalysis(
                at: baseline, settle: 0, queue: queue, discovery: [.page(personal)])
            guard case .run(let job) = step else { throw TestError.noJob }
            try await store.finishHandwriting(job, removed: removing, added: adding, at: baseline)
        }
        try await index(0, adding: [note()], removing: [])
        let match = try #require(try await store.searchHandwriting("matin", rule: "mock").matches.first)
        let candidate = try #require(try await store.studyOverview().suggestions.first)
        #expect(candidate.reference == nil)
        try await store.edit(candidate, question: "My question", answer: "matin", reference: match)
        let edited = try #require(try await store.studyOverview().suggestions.first)
        #expect(edited.reference == match)
        try await store.decide(edited, as: .accepted, at: baseline)
        try await index(1, adding: [note("elsewhere", x: 0.7)], removing: [])
        let intact = try #require(try await store.studyOverview().cards.first)
        #expect(!intact.needsConfirmation && intact.item.reference?.source.revision == 2)
        try await index(2, adding: [], removing: [match.id])
        let reopened = CanvasStore(databaseURL: url)
        let obsolete = try #require(try await reopened.studyOverview().cards.first)
        #expect(obsolete.needsConfirmation && obsolete.item.source.isCurrent)
        await #expect(throws: StudyError.notReady) {
            try await reopened.rate(intact, grade: .good, eventID: UUID(), at: baseline)
        }
        try await reopened.keepCard(obsolete)
        let kept = try #require(try await reopened.studyOverview().cards.first)
        #expect(!kept.needsConfirmation && kept.item.reference == nil && kept.id == intact.id)
        try await reopened.rate(kept, grade: .good, eventID: UUID(), at: baseline)
        #expect(try await reopened.studyOverview().recentReviews.count == 1)
    }
}

@Test func geometryOnlyRequiresUserTextBeforeAcceptance() async throws {
    try await withStudyStore { store, _ in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        try await store.save(Data([1]), for: page, expecting: 0)
        let job = try await studyJob(store)
        let line = RecognizedLine(
            line: InkLine(indices: [0, 1], region: region(0.2, 0.2), signature: Data([9])), text: "")
        let input = try #require(StudyInput.notes([line]).first)
        try await store.finishLearning(job, unchanged: [], drafts: [input.draft(nil)], at: baseline)
        let empty = try #require(try await store.studyOverview().suggestions.first)
        #expect(empty.method == .manual)
        await #expect(throws: StudyError.outdated) { try await store.decide(empty, as: .accepted) }
        try await store.edit(empty, question: "Recall", answer: "Response")
        let filled = try #require(try await store.studyOverview().suggestions.first)
        try await store.decide(filled, as: .accepted)
        #expect(try await store.studyOverview().cards.first?.item.answer == "Response")
    }
}

@Test func printedLayoutUpgradeDoesNotRewriteEditsOrDuplicateAnEnrolledOrDismissedSelection() async throws {
    for decision in ["edit","accept","dismiss"] {
        try await withStudyStore { store, url in
            let book = try await store.importPDF(title:"Geometry",original:Data([21]),pageCount:1)
            let page = try #require(try await store.pages(in: book).first?.id)
            _ = try await store.save(Data([1]),for:page,expecting:0)
            let job = try await studyJob(store)
            let original = try #require(MarkGrouping(pageLayout).inputs(
                marks:[mark(.highlight,region(0.2,0.4))],notes:[]).first)
            var wrong = original.evidence
            wrong.focus = Fragment("line morning",at:region(0.1,0.39,0.27,0.05))
            let prior = StudyInput(key:"print/old", evidence:wrong)
            #expect(try await store.finishLearning(job,unchanged:[],drafts:[prior.draft(nil)],at:baseline))
            let item = try #require(try await store.studyOverview().suggestions.first)
            if decision == "edit" { try await store.edit(item,question:"Revised",answer:"My own") }
            else { try await store.decide(item,as:decision=="accept" ? .accepted : .dismissed) }
            let other = try #require(MarkGrouping(pageLayout).inputs(
                marks:[mark(.highlight,region(0.65,0.4))],notes:[]).first)
            guard case .run(let next) = try await store.nextAnalysis(at:baseline,settle:0,queue:.learning("new-layout"))
            else { throw TestError.noJob }
            #expect(try await store.finishLearning(next,unchanged:[],drafts:[original.draft(nil),other.draft(nil)],at:baseline))
            let reopened = try await CanvasStore(databaseURL:url).studyOverview()
            #expect(reopened.suggestions.filter { $0.id != item.id }.map(\.excerpt) == ["Exercise morning"])
            if decision == "edit" {
                let edited = try #require(reopened.suggestions.first { $0.id == item.id })
                #expect(edited.question == "Revised" && edited.answer == "My own" && edited.editVersion == 1)
            } else if decision == "accept" {
                #expect(reopened.cards.map(\.id) == [item.id])
            } else {
                #expect(reopened.suggestions.count == 1 && reopened.cards.isEmpty)
            }
        }
    }
}

@Test func unifiedReadingKeepsUnmarkedWritingAndChecksQuotedAnswers() async throws {
    let row = note("theta = angle")
    let focus = try #require(UnifiedReading.candidates(layout: pageLayout, strokes: [], lines: [row]).first)
    #expect(focus.evidence.origin == .handwriting)
    let marks = [mark(.highlight, row.line.region)]
    let emphasized = try #require(UnifiedReading.candidates(layout: nil, strokes: marks, lines: [row]).first)
    #expect(emphasized.evidence.focus == focus.evidence.focus)
    #expect(!emphasized.evidence.context.isEmpty)
    let bad = UnifiedReading { _ in
        #"{"intent":"learn","question":"theta?","answer":"invented","refs":[]}"#
    }
    await #expect(throws: CloudLesson.Failure.self) { try await bad.proposal(focus.evidence) }
    let skip = UnifiedReading { _ in
        #"{"intent":"ignore","question":"","answer":"","refs":[]}"#
    }
    #expect(try await skip.proposal(focus.evidence) == nil)
}
