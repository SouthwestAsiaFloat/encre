import Foundation
import Testing
@testable import EncreCore

private let openAnswer = """
    {"chapters":[{"ref":1,"page":2,"title":"Ríos"},{"ref":2,"page":4,"title":"水の旅"}],"after":{"ref":3,"page":5}}
    """
private func openPlan() throws -> DocumentPlan {
    try DocumentPlanner.plan(.init(pages: [
        .init(lines: ["Ríos......42", "水の旅......1", "资料......9"]),
        .init(lines: ["Ríos"]), .init(lines: ["x → y"]), .init(lines: ["水の旅"]),
        .init(lines: ["资料"])
    ]), scope: .directory)
}

@Test func documentLetsReaderChooseEvenWithContradictoryNonNumericHeadings() async throws {
    let plan = try openPlan()
    #expect(plan.clues.map(\.pages) == [[2],[4],[5]])
    #expect(plan.clues.map(\.hint) == [42,1,9])
    var calls = [TeachingTurn]()
    let index = try await plan.read { call in
        calls.append(call)
        return openAnswer
    }
    #expect(index.chapters.map(\.start) == [2,4])
    #expect(index.chapters.map(\.end) == [3,4])
    #expect(index.chapter(at: 3)?.title == "Ríos")
    #expect(index.chapter(at: 1) == nil && index.chapter(at: 5) == nil)
    #expect(calls.count == 2 && calls[0].instructions != calls[1].instructions)
    #expect(calls[0].prompt == calls[1].prompt && !calls[0].prompt.contains("x → y"))
    #expect(try JSONDecoder().decode(DocumentIndex.self, from: JSONEncoder().encode(index)) == index)
}

@Test func documentDoesNotPersistPartialOrUnverifiableResponses() async throws {
    let plan = try openPlan()
    for invalid in [
        "", "{}", #"{"chapters":[],"after":null}"#, openAnswer.replacingOccurrences(of:"水の旅",with:"伪造"),
        openAnswer.replacingOccurrences(of:"\"page\":4",with:"\"page\":2"),
        openAnswer.replacingOccurrences(of:"\"ref\":1",with:"\"ref\":222"),
        openAnswer.replacingOccurrences(of:"\"page\":5",with:"\"page\":6"),
        openAnswer.replacingOccurrences(of:"\"page\":2",with:"\"page\":1"),
        openAnswer.replacingOccurrences(of:"\"ref\":3",with:"\"ref\":2"),
        openAnswer.replacingOccurrences(of:"\"after\":",with:"\"unused\":true,\"after\":")
    ] {
        #expect(throws: (any Error).self) { try plan.checked(invalid, rows: plan.clues) }
    }
    await #expect(throws: DocumentPlan.Failure.self) {
        var count = 0
        _ = try await plan.read { _ in
            count += 1
            return count == 1 ? openAnswer : #"{"chapters":[{"ref":1,"page":2,"title":"Ríos"}],"after":null}"#
        }
    }
}

@Test func documentPageModeReadsAllPagesWithoutAnOutlineAndKeepsGlobalAddresses() async throws {
    let pages = (1...255).map { n in DocumentPage(lines: ["序列 \(n)", String(repeating: "内", count: 93)]) }
    let plan = try DocumentPlanner.plan(.init(pages: pages), scope: .pages)
    let groups = try plan.slices()
    #expect(groups.count > 1)
    #expect(groups.flatMap { $0 }.map(\.id) == Array(1...255))
    var count = 0
    let result = try await plan.read { turn in
        _ = try CloudLesson.deepseek.payload(turn)
        defer { count += 1 }
        let ref = count < groups.count ? groups[count][0].id : 1
        return #"{"boundaries":[{"page":\#(ref),"kind":"topic","title":"一条主线"}]}"#
    }
    #expect(result.chapter(at: 255)?.start == 1)
    #expect(count == groups.count + 2 && count == plan.maximumRequests)
}

@Test func originalPDFProjectionSurvivesReopenAndDefersToManualBoundariesAndMoves() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "Private", original: Data([42]), pageCount: 5)
        let ticket = try #require(try await store.documentTicket(in: book))
        let index = try await openPlan().read { _ in openAnswer }
        let extra = try await store.insertPDF(Data([7]), pages: 10..<14, in: book, at: 5)
        #expect(try await store.documentTicket(in: book) == ticket)
        try await store.saveDocument(index, for: ticket)
        await #expect(throws: StudyError.self) { try await store.saveDocument(index, for: ticket) }
        let other = CanvasStore(databaseURL: url)
        let guide = try #require(try await other.documentGuide(book: book, page: ticket.pages[2]))
        #expect(guide.title == "Ríos" && guide.previous == ticket.pages[1] && guide.next == nil)
        #expect(try await other.documentGuide(book: book, page: extra) == nil)
        let manual = ticket.pages[2]
        try await other.setChapter(.start, at: manual, title: "私有标题")
        try await other.setChapter(.join, at: ticket.pages[3])
        let adjusted = try #require(try await other.documentGuide(book: book, page: manual))
        #expect(adjusted.title == "私有标题" && adjusted.previous == nil && adjusted.next == ticket.pages[3])
        try await other.movePage(ticket.pages[0], in: book, to: 4)
        #expect(try await other.documentGuide(book: book, page: ticket.pages[0])?.physical == 1)
        #expect(try await other.documentGuide(book: book, page: ticket.pages[1])?.physical == 2)
        let current = try #require(try await store.documentTicket(in: book))
        try await other.clearDocument(in: book)
        await #expect(throws: StudyError.self) { try await store.saveDocument(index, for: current) }
        #expect(try await other.documentGuide(book: book, page: ticket.pages[1])?.title == nil)
        #expect(try await other.documentGuide(book: book, page: manual)?.title == "私有标题")
        #expect(try await store.pdfOriginal(page: ticket.pages[0]) == Data([42]))
    }
}

@Test func pastedPagesAndArchivedBooksNeverGrantOriginalFileAccess() async throws {
    try await withStudyStore { store, _ in
        let notes = try await store.createNotebook(title: "Notes", paper: .plain)
        _ = try await store.insertPDF(Data([1]), pages: 12..<14, in: notes, at: 1)
        #expect(try await store.documentTicket(in: notes) == nil)
        let book = try await store.importPDF(title: "Book", original: Data([7]), pageCount: 5)
        let ticket = try #require(try await store.documentTicket(in: book))
        let result = try await openPlan().read { _ in openAnswer }
        try await store.setArchived(true, notebook: book)
        #expect(try await store.documentTicket(in: book) == nil)
        await #expect(throws: StudyError.self) { try await store.saveDocument(result, for: ticket) }
    }
}

@Test func pageImageReaderRequiresImagesAndAuditsItsOwnTranscripts() async throws {
    let frame = Data([255,216,255,1])
    #expect(throws: DocumentPlan.Failure.self) { try DocumentPictures(images: []) }
    #expect(throws: DocumentPlan.Failure.self) { try DocumentPictures(images: [Data([1])]) }
    #expect(throws: DocumentPlan.Failure.self) { try DocumentPictures(images: Array(repeating: frame, count: 19)) }
    let visual = try DocumentPictures(images: [frame, frame])
    var kinds = [TeachingTurn.Purpose]()
    let result = try await visual.read { turn in
        kinds.append(turn.purpose)
        if turn.purpose == .readInk {
            #expect(turn.view?.jpeg == frame)
            return #"{"evidence":"实地调查","blank":false}"#
        }
        #expect(turn.view == nil)
        return #"{"boundaries":[{"page":1,"kind":"topic","title":"实地调查"}]}"#
    }
    #expect(kinds == [.readInk, .readInk, .chapters, .chapters])
    #expect(result.chapter(at: 2)?.start == 1)
}

@Test func grantIsCapturedOnlyAtImportAndAnInterruptedSendCannotRunTwice() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "new", original: Data([1]), pageCount: 2)
        let id = UUID()
        let job = try #require(try await store.pendingDocument(in: book, importedWith: id, pictures: true))
        let reopened = CanvasStore(databaseURL: url)
        let pending = try #require(try await reopened.pendingDocument(in: book))
        #expect(pending.authorization == id && pending.pictures)
        #expect(try await !store.beginDocument(pending, marks: [], connection: UUID()))
        try await reopened.revokeDocumentGrants()
        #expect(try await !store.beginDocument(job, marks: [], connection: id))
        let local = try #require(try await store.pendingDocument(in: book, importedWith: id))
        #expect(local.authorization == nil && !local.pictures)
        #expect(try await store.beginDocument(local, marks: [.init(page: 1, title: "Intro")], connection: nil))
        #expect(try await reopened.pendingDocument(in: book, importedWith: id) == nil)
        #expect(try await reopened.documentGuide(book: book, page: job.ticket.pages[1])?.bookmark == "Intro")
        let second = try await store.importPDF(title: "second", original: Data([2]), pageCount: 1)
        let send = try #require(try await store.pendingDocument(in: second, importedWith: id))
        #expect(try await store.beginDocument(send, marks: [], connection: id))
        #expect(try await !reopened.beginDocument(send, marks: [], connection: id))
        #expect(try await reopened.pendingDocument(in: second) == nil)
    }
}

private actor RecordedProposals {
    var requests = [Evidence]()
    var pages = [Int]()
    func read(_ i: Int) -> PrintLayout {
        pages.append(i)
        let area = PageRegion(x: 0.2, y: 0.2, width: 0.3, height: 0.04)!
        if i != 2 {
            return PrintLayout(words: [Fragment(i == 1 ? "fin du cours" : "WRONG CHAPTER", at: area)], scanned: false)
        }
        return PrintLayout(words: [Fragment("une", at: PageRegion(x: 0.1, y: 0.2, width: 0.09, height: 0.04)!),
                                   Fragment("rive", at: area)], scanned: false)
    }
    func propose(_ e: Evidence) -> ModelProposal? {
        requests.append(e)
        guard e.context.contains("Ríos"), e.context.contains("fin du cours") else { return nil }
        return .init(question: "Au bord du fleuve, quel nom complète « une … » ?", answer: "rive", quote: "une rive")
    }
}

@Test func actualLearningJobUsesSameChapterNeighboursAndUpdatesOnlyTheOriginalProposal() async throws {
    try await withStudyStore { store, _ in
        let log = RecordedProposals()
        let engine = LearningEngine(parser: 7, geometry: { _ in
            let mark = InkStroke(id: UUID(), region: PageRegion(x: 0.2, y: 0.2, width: 0.3, height: 0.04)!,
                                 geometry: Data([9]), mark: .highlight)
            return HandwritingPage(strokes: [mark]) { _ in nil }
        }, read: { _, position in await log.read(position) }, propose: { await log.propose($0) })
        let book = try await store.importPDF(title: "ignored", original: Data([1]), pageCount: 5)
        let ticket = try #require(try await store.documentTicket(in: book))
        let runtime = AgentRuntime(store: store, settle: 0, render: mask, extract: LocalSample.extract, learning: engine)
        await runtime.resume()
        #expect(try await store.studyOverview().suggestions.isEmpty)
        _ = try await store.save(Data([3]), for: ticket.pages[2], expecting: 0)
        await runtime.wake()
        try await eventually { try await store.studyOverview().suggestions.count == 1 }
        let first = try #require(try await store.studyOverview().suggestions.first)
        #expect(first.method == .cloze)
        let index = try await openPlan().read { _ in openAnswer }
        try await store.saveDocument(index, for: ticket)
        await runtime.wake()
        try await eventually { try await store.studyOverview().suggestions.first?.method == .device }
        let updated = try #require(try await store.studyOverview().suggestions.first)
        #expect(first.id == updated.id && updated.answer == "rive")
        #expect(updated.source.pageID == ticket.pages[2] && updated.excerpt == "une rive")
        #expect(updated.evidence?.context == first.evidence?.context)
        #expect(await log.pages == [2,1])
        #expect(await log.requests.count == 2)
        #expect(await log.requests.last?.context.contains("WRONG CHAPTER") == false)
        try await store.decide(updated, as: .accepted)
        try await store.setChapter(.start, at: ticket.pages[2], title: "其他主题")
        await runtime.wake()
        let cards = try await store.studyOverview().cards
        #expect(cards.count == 1 && cards[0].item.answer == "rive")
        await runtime.suspend()
    }
}

@Test func verifiedExclusionDoesNotInheritAnUnrelatedBookmark() async throws {
    try await withStudyStore { store, url in
        let id = try await store.importPDF(title: "Private", original: Data([8]), pageCount: 5)
        let job = try #require(try await store.pendingDocument(in: id))
        let marks = [DocumentIndex.Entry(page: 5, title: "Unreliable"), .init(page: 1, title: "Front cover")]
        #expect(try await store.beginDocument(job, marks: marks, connection: nil))
        let end = job.ticket.pages[4]
        #expect(try await store.documentGuide(book: id, page: end)?.bookmark == "Unreliable")
        let result = try await openPlan().read { _ in openAnswer }
        try await store.saveDocument(result, for: job.ticket)
        let reopened = CanvasStore(databaseURL: url)
        for page in [job.ticket.pages[0], end] {
            let guide = try #require(try await reopened.documentGuide(book: id, page: page))
            #expect(guide.bookmark == nil && guide.title == nil && guide.previous == nil && guide.next == nil)
        }
    }
}

private func cell(_ text: String, _ x: Double, _ y: Double) -> Fragment {
    Fragment(text, at: PageRegion(x: x, y: y, width: 0.13, height: 0.025)!)
}

@Test func supportIsAddressedByPageAndColumnAndOnlySelectedRowsAreSaved() throws {
    let guide = DocumentGuide(physical: 8, title: "Essais", section: nil, bookmark: nil, previous: 7, next: nil)
    let focus = cell("104", 0.6, 0.31)
    let excerpt = Evidence(origin: .ocr, focus: focus, line: [focus], context: "", note: nil)
    let input = StudyInput(key: "mark", evidence: excerpt)
    let here = [cell("série A", 0.08, 0.22), cell("cuivre", 0.08, 0.31), focus]
    let earlier = [cell("température", 0.1, 0.7), cell("degrés", 0.6, 0.7)]
    let oriented = guide.orient(excerpt, on: here, before: earlier, after: [cell("Other chapter", 0.08, 0.1)])
    let support = try #require(oriented.printedSupport)
    #expect(support.map(\.page) == [7, 8, 8])
    #expect(support.first?.cells == earlier)
    #expect(support.last?.cells == Array(here.suffix(2)))
    #expect(oriented.context.contains("cuivre") && oriented.context.contains("degrés"))
    #expect(!oriented.context.contains("Other chapter") && oriented.context.contains("\"x\":600"))
    #expect(oriented.focus == focus && oriented.excerpt == "104")
    func proposal(_ refs: [Int], answer: String = "104") -> ModelProposal {
        .init(question: "Combien de degrés pour le cuivre ?", answer: answer, quote: "104", refs: refs)
    }
    let draft = input.draft(proposal([3, 1]), available: support)
    #expect(draft.method == .device && draft.answer == "104")
    #expect(draft.input.evidence.context.isEmpty && draft.input.evidence.line == [focus])
    #expect(draft.input.evidence.printedSupport == [support[0], support[2]])
    for invalid in [[0], [-1], [4], [1, 1], [Int.max]] {
        let result = input.draft(proposal(invalid), available: support)
        #expect(result.method != .device && result.input.evidence.printedSupport == nil)
    }
    // A heading or adjacent line cannot become the answer to an unrelated mark.
    for answer in ["degrés", "Essais", "série A"] {
        #expect(input.draft(proposal([1, 2], answer: answer), available: support).method != .device)
    }
    let unknown = DocumentGuide(physical: 8, title: nil, section: nil, bookmark: nil, previous: nil, next: nil)
    let adjacent = unknown.orient(excerpt, on: here, before: earlier, after: [])
    #expect(adjacent.context.contains("cuivre") && !adjacent.context.contains("degrés"))
    let reopened = try JSONDecoder().decode(Evidence.self, from: JSONEncoder().encode(draft.input.evidence))
    #expect(reopened == draft.input.evidence)
}

private actor ConditionalReader {
    var seen = [Evidence]()
    func read(_ i: Int) -> PrintLayout {
        let content = i == 1 ? [cell("Le débit en litres", 0.2, 0.7)] : [
            cell("canal", 0.08, 0.31), cell("sept", 0.6, 0.31)
        ]
        return PrintLayout(words: content, scanned: false)
    }
    func decide(_ source: Evidence) -> ModelProposal {
        seen.append(source)
        guard source.context.contains("Le débit en litres"), source.context.contains("canal") else {
            return .init(question: "", answer: " ", quote: "")
        }
        return .init(question: "Quel est le débit du canal, en litres ?", answer: "sept", quote: "sept", refs: [1, 2])
    }
}

@Test func declinedMarkWaitsForNewContextAndReopensWithOnlyCitedOriginalRows() async throws {
    try await withStudyStore { store, url in
        let reader = ConditionalReader()
        let engine = LearningEngine(parser: 7, geometry: { _ in
            let stroke = InkStroke(id: UUID(), region: cell("sept", 0.6, 0.31).region, geometry: Data([9]), mark: .circle)
            return HandwritingPage(strokes: [stroke]) { _ in nil }
        }, read: { _, i in await reader.read(i) }, propose: { await reader.decide($0) })
        let book = try await store.importPDF(title: "cours", original: Data([1]), pageCount: 5)
        let ticket = try #require(try await store.documentTicket(in: book))
        let page = ticket.pages[2]
        let runtime = AgentRuntime(store: store, settle: 0, render: mask, extract: LocalSample.extract, learning: engine)
        _ = try await store.save(Data([1]), for: page, expecting: 0)
        await runtime.resume()
        try await eventually {
            try await store.studyOverview().analyses.contains { $0.pageID == page && $0.state == .completed }
        }
        #expect(await reader.seen.count == 1)
        #expect(try await store.studyOverview().suggestions.isEmpty)
        let reopened = CanvasStore(databaseURL: url)
        let guide = try #require(try await reopened.documentGuide(book: book, page: page))
        #expect(try await reopened.documentUse(guide, on: page).declined.count == 1)
        _ = try await store.save(Data([2]), for: page, expecting: 1)
        await runtime.wake()
        try await eventually {
            try await store.studyOverview().analyses.contains { $0.pageID == page && $0.state == .completed && $0.revision == 2 }
        }
        #expect(await reader.seen.count == 1)
        let index = try await openPlan().read { _ in openAnswer }
        try await store.saveDocument(index, for: ticket)
        await runtime.wake()
        try await eventually { try await store.studyOverview().suggestions.count == 1 }
        let result = try #require(try await reopened.studyOverview().suggestions.first)
        #expect(result.source.pageID == page && result.answer == "sept" && result.method == .device)
        #expect(result.evidence?.printedSupport?.map(\.page) == [2, 3])
        #expect(result.evidence?.context.isEmpty == true && result.excerpt == "sept")
        #expect(await reader.seen.count == 2)
        _ = try await store.save(Data([3]), for: page, expecting: 2)
        await runtime.wake()
        try await eventually { try await store.studyOverview().suggestions.first?.source.revision == 3 }
        #expect(await reader.seen.count == 2)
        try await store.setChapter(.start, at: page, title: "Autre sujet")
        await runtime.wake()
        try await eventually { try await store.studyOverview().suggestions.isEmpty }
        #expect(await reader.seen.count == 3)
        await runtime.suspend()
    }
}

@Test func lateDeclineCannotRemoveUserEditedOrAcceptedQuestion() async throws {
    for accepted in [false, true] {
        try await withStudyStore { store, _ in
            let book = try await store.importPDF(title: "Sets", original: Data([4]), pageCount: 1)
            let ticket = try #require(try await store.documentTicket(in: book))
            let page = ticket.pages[0]
            let focus = cell("A", 0.5, 0.3)
            let source = Evidence(origin: .pdf, focus: focus, line: [cell("set", 0.34, 0.3), focus], context: "", note: nil)
            let mark = StudyInput(key: "k", evidence: source, markedOffset: 4)
            _ = try await store.save(Data([1]), for: page, expecting: 0)
            guard case .run(let first) = try await store.nextAnalysis(at: .now, settle: 0, queue: .learning("test"))
            else { throw TestError.noJob }
            try await store.finishLearning(first, unchanged: [], drafts: [mark.draft(nil)], at: .now)
            let item = try #require(try await store.studyOverview().suggestions.first)
            try await store.setChapter(.start, at: page, title: "Set")
            guard case .run(let next) = try await store.nextAnalysis(at: .now, settle: 0, queue: .learning("test"))
            else { throw TestError.noJob }
            let guide = try #require(try await store.documentGuide(book: book, page: page))
            if accepted { try await store.decide(item, as: .accepted) }
            else { try await store.edit(item, question: "My edit", answer: "A") }
            try await store.finishLearning(next, unchanged: [], drafts: [], document: guide,
                                           declined: ["k": mark.evidenceDigest()], at: .now)
            let overview = try await store.studyOverview()
            if accepted { #expect(overview.cards.first?.item.id == item.id) }
            else { #expect(overview.suggestions.first?.question == "My edit") }
        }
    }
}

@Test func pageExcerptsUsePhysicalAddressesEvenWhenOcrSkipsASheet() async throws {
    let source = DocumentSource(pages: [
        .init(lines: []), .init(lines: ["Un fleuve"]), .init(lines: []),
        .init(lines: ["L'embouchure"]), .init(lines: ["Mentions légales"])
    ])
    let plan = try DocumentPlanner.plan(source, scope: .pages)
    let body = #"{"boundaries":[{"page":2,"kind":"topic","title":"Un fleuve"},{"page":5,"kind":"backMatter","title":"Mentions légales"}]}"#
    let index = try await plan.read { turn in
        #expect(!turn.prompt.contains(#""id":"#) && !turn.prompt.contains(#""pageCount":"#))
        #expect(turn.prompt.contains(#""page":4"#))
        return body
    }
    #expect(index.chapter(at: 4)?.start == 2 && index.chapter(at: 5) == nil)
    #expect(index.chapter(at: 1) == nil && index.chapter(at: 2)?.end == 4)
    let normal = #"{"boundaries":[{"page":2,"kind":"topic","title":"Un fleuve"}]}"#
    let whole = try await plan.read { _ in normal }
    #expect(whole.chapter(at: 5)?.start == 2)
    var count = 0
    await #expect(throws: DocumentPlan.Failure.disagreement) {
        _ = try await plan.read { _ in
            count += 1
            return count == 1 ? body : normal
        }
    }
    for wrong in [
        body.replacingOccurrences(of: #""page":2"#, with: #""page":3"#),
        body.replacingOccurrences(of: #""page":5"#, with: #""page":6"#),
        body.replacingOccurrences(of: #""page":5"#, with: #""page":2"#),
        body.replacingOccurrences(of: #""page":5"#, with: #""ref":2,"page":5"#),
        body.replacingOccurrences(of: "topic", with: "backMatter"),
        #"{"boundaries":[]}"#, #"{"boundaries":[{"page":5,"kind":"backMatter","title":"X"}]}"#
    ] {
        #expect(throws: DocumentPlan.Failure.self) { try plan.checked(wrong, rows: plan.clues) }
    }
}

@Test func aRawBookmarkCannotChangeTheQuestionPrompt() throws {
    let cell = Fragment("What the learner wrote", at: PageRegion(x: 0.1, y: 0.4, width: 0.55, height: 0.08)!)
    let source = Evidence(origin: .pdf, focus: cell, line: [cell], context: "local", note: nil)
    let unknown = DocumentGuide(physical: 7, title: nil, section: nil, bookmark: nil, previous: nil, next: nil)
    let misleading = DocumentGuide(physical: 7, title: nil, section: nil, bookmark: "Unverified text",
                                   previous: nil, next: nil)
    #expect(misleading.orient(source, before: [], after: []) == source)
    let second = Fragment("Nearby", at: PageRegion(x: 0.1, y: 0.6, width: 0.51, height: 0.08)!)
    let rows = [cell, second]
    let reference = unknown.orient(source, on: rows, before: [], after: [])
    #expect(reference.printedSupport?.count == 1)
    #expect(misleading.orient(source, on: rows, before: [], after: []) == reference)
}

@Test func preserveTheRowsThatExplainAContinuationWithoutCrossingAnExcludedSheet() throws {
    let mark = cell("48", 0.7, 0.25)
    let evidence = Evidence(origin: .pdf, focus: mark, line: [mark], context: "", note: nil)
    let guide = DocumentGuide(physical: 27, title: "Observations", section: nil, bookmark: nil,
                              previous: 920, next: nil)
    let rows = [cell("Lengths in µm", 0.11, 0.44), cell("Trial", 0.11, 0.51), cell("Value", 0.7, 0.51),
                cell("Preliminary", 0.11, 0.62), cell("8", 0.7, 0.62),
                cell("Continued", 0.11, 0.78), cell("xxvi", 0.1, 0.95)]
    let seen = guide.orient(evidence, on: [mark], before: rows, after: [cell("Outside", 0.1, 0.2)])
    let support = try #require(seen.printedSupport)
    #expect(support.allSatisfy { $0.page == 26 })
    #expect(support.flatMap(\.cells) == rows)
    #expect(!seen.context.contains("Outside"))
    let dense = (0..<80).map { i in
        Fragment(String(repeating: "A", count: 55),
                 at: PageRegion(x: 0.1, y: Double(i) * 0.011, width: 0.8, height: 0.009)!)
    }
    let clip = guide.orient(evidence, on: [mark], before: dense, after: [])
    let saved = try #require(clip.printedSupport).flatMap(\.cells)
    #expect(!saved.isEmpty && saved.count < dense.count && saved.last == dense.last)
    #expect(saved.reduce(0) { $0 + $1.text.count + 12 } <= 1_120)
}

@Test func longUnwrappedTextStillDeliversEachPhysicalPageWithinTheImportBudget() async throws {
    // Some text layers expose one paragraph per page, with no line breaks at all.
    let pages = (1...500).map { n in
        DocumentPage(lines: ["页面 \(n) " + String(repeating: "多字节正文内容", count: 75)])
    }
    let plan = try DocumentPlanner.plan(.init(pages: pages), scope: .pages)
    let batches = try plan.slices()
    #expect(plan.maximumRequests <= 20)
    #expect(batches.flatMap { $0 }.flatMap(\.pages) == Array(1...pages.count))
    for group in batches {
        let request = try plan.turn(group, part: true)
        #expect(request.prompt.utf8.count <= 20_000)
        #expect(group.allSatisfy { row in
            guard let n = row.pages.first, let original = pages[n - 1].lines.first else { return false }
            return original.hasPrefix(row.text) && row.text.hasPrefix("页面 \(n) ")
        })
    }
    // Include enough distinct candidates to exercise the smaller global review input.
    var calls = 0
    let result = try await plan.read { turn in
        let source = try #require(try JSONSerialization.jsonObject(with: Data(turn.prompt.utf8)) as? [String: Any])
        let lines = try #require(source["items"] as? [[String: Any]])
        #expect(turn.prompt.utf8.count <= 20_000)
        let proposals = calls < batches.count ? Array(lines.prefix(2)) : Array(lines.prefix(1))
        if calls >= batches.count { #expect(lines.count == batches.count * 2) }
        calls += 1
        let starts = try proposals.map { entry -> [String: Any] in
            let number = try #require(entry["page"] as? Int)
            return ["page": number, "title": "主题", "kind": "topic"]
        }
        let body = try JSONSerialization.data(withJSONObject: ["boundaries": starts])
        return String(decoding: body, as: UTF8.self)
    }
    #expect(result.chapter(at: pages.count)?.start == 1 && calls == plan.maximumRequests)
}
