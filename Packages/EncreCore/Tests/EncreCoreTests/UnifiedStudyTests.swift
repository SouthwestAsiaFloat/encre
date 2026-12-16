import Foundation
import Testing
@testable import EncreCore

private actor PageTurns {
    var turns = [TeachingTurn]()

    func respond(_ turn: TeachingTurn) throws -> String {
        turns.append(turn)
        _ = try CloudLesson.deepseek.payload(turn)
        if turn.purpose == .chapters {
            let request = try JSONSerialization.jsonObject(with: Data(turn.prompt.utf8)) as? [String: Any]
            let pages = try #require(request?["pages"] as? [[String: Any]])
            let items = try pages.enumerated().map { i, page in
                let rows = try #require(page["rows"] as? [[String: Any]])
                return InkChapters.Page(edge: i == 0 ? .start : .same,
                    groups: [.init(title: "Le matin", rows: Array(1...rows.count))], skip: [])
            }
            return String(decoding: try JSONEncoder().encode(InkChapters.Decision(pages: items)), as: UTF8.self)
        }
        #expect(turn.purpose == .readInk)
        #expect(turn.instructions.contains("逐字连续"))
        #expect(turn.prompt.contains("Le matin"))
        #expect(turn.prompt.contains("added"))
        return """
            {"intent":"learn","cards":[{"row":1,"focus":"matin","answer":"早上","question":"Que signifie matin ?","refs":[1]}]}
            """
    }
}

private let compositeBytes = Data([255,216,255,7])

private func studyRuntime(_ store: CanvasStore, _ access: LessonAccess) -> AgentRuntime {
    let index = HandwritingIndexer(version: "demo") { data in
        let id = UUID(uuidString: "2E31ED82-049A-46D9-BE69-8D746319526D")!
        let strokes = data.first == 0 ? [] : [InkStroke(id: id, region: .whole, geometry: data)]
        return HandwritingPage(strokes: strokes) { _ in nil }
    }
    let engine = LearningEngine(parser: 3, geometry: index.prepare, read: { data, index in
        #expect(index == 0)
        let scanned = data.first == 2
        return PrintLayout(words: [Fragment(scanned ? "matin photo" : "matin PDF", at: .whole)], scanned: scanned)
    }, access: access, composite: { original, index, drawing in
        #expect(index == 0)
        return compositeBytes + original + drawing
    }, propose: { _ in nil })
    return AgentRuntime(store: store, settle: 0, render: mask, extract: LocalSample.extract,
                        handwriting: index, learning: engine, outline: PageIndexer())
}

private func grantStudy(_ access: LessonAccess, _ store: CanvasStore, _ book: Int64, documents: Bool) async throws {
    try await access.enable(.deepseek, key: "offline-test-grant", notebook: book, store: store,
        automaticChapters: true, combinesPages: true, includeStudyContext: true,
        render: { _, _ in compositeBytes }, allowOverview: true, allowDocuments: documents)
}

private func localStudy(_ store: CanvasStore) async throws {
    while case .run(let job) = try await store.nextAnalysis(at: .now, settle: 0, queue: .handwriting("lines-1/demo")) {
        let line = InkLine(indices: [0], region: .whole, signature: Data([5]))
        let added = job.pdfIndex == nil ? [RecognizedLine(line: line, text: "bonjour cahier")] : []
        _ = try await store.finishHandwriting(job, removed: [], added: added, at: .now)
    }
    while case .run(let job) = try await store.nextAnalysis(at: .now, settle: 0, queue: .learning("study-1/3/lines-1/demo")) {
        _ = try await store.finishLearning(job, unchanged: [], drafts: [], at: .now)
    }
}

@Test func foregroundMixedStudyUsesOneChapterAndPublishesOnlyOnce() async throws {
    try await withStudyStore { store, url in
        let book = try await store.createNotebook(title: "private title", paper: .plain)
        let hand = try #require(try await store.pages(in: book).first?.id)
        let pdf = try await store.insertPDF(Data([1]), pages: 0..<1, in: book, at: 0, photo: false)
        let photo = try await store.insertPDF(Data([2]), pages: 0..<1, in: book, at: 1, photo: true)
        for page in [hand,pdf,photo] { try await store.save(Data([3]), for: page, expecting: 0) }
        try await localStudy(store)
        let log = PageTurns()
        let access = await LessonAccess { _, turn, _ in try await log.respond(turn) }
        let runtime = studyRuntime(store, access)
        try await grantStudy(access, store, book, documents: true)
        for _ in 1...2 {
            try await runtime.prepareUnified(in: book, focus: photo, access: access, local: { _ in throw TestError.snapshot })
        }
        let turns = await log.turns
        #expect(turns.count == 3)
        let first = try #require(turns.first)
        #expect(first.purpose == .chapters)
        #expect(first.prompt.contains("matin PDF") && first.prompt.contains("matin photo"))
        #expect(first.prompt.contains("bonjour cahier"))
        #expect(!first.prompt.contains("private title"))
        #expect(turns.compactMap { $0.view?.jpeg } == [compositeBytes + Data([2,3]), compositeBytes + Data([1,3])])
        let saved = try await CanvasStore(databaseURL: url).studyOverview().suggestions
        #expect(Set(saved.map { $0.source.pageID }) == [pdf, photo])
        #expect(saved.allSatisfy { $0.answer == "早上" && $0.method == .deepSeek })
        #expect(await access.imagesLeft == 4)
    }
}

@Test func oldHandwritingGrantNeverIncludesDocumentContents() async throws {
    try await withStudyStore { store, _ in
        let book = try await store.createNotebook(title: "local", paper: .plain)
        let hand = try #require(try await store.pages(in: book).first?.id)
        let pdf = try await store.insertPDF(Data([1]), pages: 0..<1, in: book, at: 0, photo: false)
        for page in [hand,pdf] { try await store.save(Data([3]), for: page, expecting: 0) }
        try await localStudy(store)
        let log = PageTurns()
        let access = await LessonAccess { _, turn, _ in try await log.respond(turn) }
        try await grantStudy(access, store, book, documents: false)
        let scope = try await access.studyGrant(in: book)
        #expect(scope.revisions[pdf] == nil)
        try await studyRuntime(store, access).prepareUnified(in: book, focus: hand, access: access, local: { _ in "" })
        let turns = await log.turns
        #expect(turns.count == 1)
        #expect(turns.first?.prompt.contains("bonjour cahier") == true)
        #expect(turns.first?.prompt.contains("matin PDF") == false)
        #expect(try await store.studiedRevisions(book)[pdf] == nil)
        await access.stop()
        #expect(await !access.allowsDocuments)
    }
}

@Test func editWhileReadingCompositeDoesNotPublishOrAdvance() async throws {
    try await withStudyStore { store, _ in
        let book = try await store.importPDF(title: "local", original: Data([1]), pageCount: 1)
        let page = try #require(try await store.pages(in: book).first?.id)
        try await store.save(Data([3]), for: page, expecting: 0)
        try await localStudy(store)
        let log = PageTurns()
        let access = await LessonAccess { _, turn, _ in
            if turn.view != nil { try await store.save(Data([4]), for: page, expecting: 1) }
            return try await log.respond(turn)
        }
        try await grantStudy(access, store, book, documents: true)
        do {
            try await studyRuntime(store, access).prepareUnified(in: book, focus: page, access: access, local: { _ in "" })
            Issue.record("Published a stale visual reading")
        } catch StudyError.outdated {}
        #expect(try await store.studiedRevisions(book).isEmpty)
        #expect(try await store.studyOverview().suggestions.isEmpty)
    }
}

@Test func crowdedPageKeepsInkNeighbourhoodAndCrossPageEdges() throws {
    let cells = (0..<80).map { i in
        Fragment(String(repeating: "a", count: 100), at: PageRegion(x: 0, y: Double(i)/100, width: 1, height: 0.008)!)
    }
    let stroke = InkStroke(id: UUID(), region: cells[73].region, geometry: Data([1]))
    let delta = InkDelta(before: [], now: [stroke])
    #expect(delta.rows(cells, relativePage: 0, budget: 200) == [73])
    #expect(delta.rows(cells, relativePage: -1, budget: 400) == [78,79])
    #expect(delta.rows(cells, relativePage: 1, budget: 400) == [0,1])
}

@Test func fullErasureRetiresVisualDraftWithoutNewModelCall() async throws {
    try await withStudyStore { store, _ in
        let book = try await store.importPDF(title: "local", original: Data([1]), pageCount: 1)
        let page = try #require(try await store.pages(in: book).first?.id)
        let log = PageTurns()
        let access = await LessonAccess { _, turn, _ in try await log.respond(turn) }
        let runtime = studyRuntime(store, access)
        for (offset, byte) in [UInt8(3), UInt8(0)].enumerated() {
            let revision = try await store.save(Data([byte]), for: page, expecting: Int64(offset))
            await runtime.resume()
            await runtime.requestHandwriting(pageID: page)
            try await eventually {
                let ready = try await store.studyOverview().analyses.contains {
                    $0.pageID == page && $0.revision == revision && $0.state == .completed
                }
                return ready
            }
            await runtime.suspend()
            try await grantStudy(access, store, book, documents: true)
            try await runtime.prepareUnified(in: book, focus: page, access: access, local: { _ in "" })
            #expect(try await store.studyOverview().suggestions.count == (byte == 0 ? 0 : 1))
            #expect(try await store.studiedRevisions(book)[page] == revision)
        }
        #expect(await log.turns.count == 2)
    }
}
