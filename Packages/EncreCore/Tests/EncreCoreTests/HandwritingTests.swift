import Foundation
import Testing

@testable import EncreCore

private func stroke(_ id: UUID, x: Double = 0.1, y: Double, height: Double = 0.04, shape: UInt8 = 0)
    -> InkStroke
{
    InkStroke(id: id, region: PageRegion(x: x, y: y, width: 0.04, height: height)!, geometry: Data([shape]))
}

private func lines(_ strokes: [InkStroke]) -> [InkLine] {
    HandwritingPage(strokes: strokes) { _ in nil }.lines()
}

@Test func inkLinesGroupAccentsAndSeparateColumnsAndAdjacentRows() throws {
    let body = UUID()
    let accent = UUID()
    let next = UUID()
    let other = UUID()
    let column = UUID()
    let input = [
        stroke(body, y: 0.1), stroke(accent, y: 0.085, height: 0.01),
        stroke(next, x: 0.15, y: 0.105), stroke(other, y: 0.158), stroke(column, x: 0.85, y: 0.1),
    ]
    let groups = lines(input)
    #expect(groups.count == 3)
    let word = try #require(groups.first)
    #expect(word.indices == [0, 1, 2])
    #expect(word.region.y < 0.085)
    #expect(word.region.x + word.region.width > 0.19)
    #expect(groups.last?.indices == [3])
    #expect(groups.map(\.signature) == lines(input).map(\.signature))
}

@Test func movingBetweenRowsInvalidatesBothAndMaskChangesSurviveEqualBounds() {
    let a = UUID()
    let b = UUID()
    let c = UUID()
    let d = UUID()
    func group(_ y: Double, _ shape: UInt8 = 0) -> [Data] {
        lines([
            stroke(a, y: 0.1), stroke(b, x: 0.15, y: y, shape: shape),
            stroke(c, y: 0.3), stroke(d, y: 0.6),
        ]).map(\.signature)
    }
    let old = group(0.1)
    let moved = group(0.3)
    let cut = group(0.1, 1)
    #expect(old.count == 3)
    #expect(Set(old).intersection(moved) == [old[2]])
    #expect(Set(old).intersection(cut) == [old[1], old[2]])
    #expect(group(0.1) == old)
}

private actor RecognitionLog {
    private(set) var calls: [[Int]] = []

    func read(_ indices: [Int], result: String?) -> String? {
        calls.append(indices)
        return result
    }
}

@Test func ordinaryPageRetriesOnlyChangedGroupsThroughSplitUndoMoveDeleteAndClear() async throws {
    try await withStudyStore { store, url in
        let book = try await store.createNotebook(title: "Cahier", paper: .plain)
        let page = try await store.appendPage(to: book, paper: .dots)
        let log = RecognitionLog()
        let a = UUID()
        let b = UUID()
        let indexer = HandwritingIndexer(version: "test") { data in
            let first = stroke(a, y: 0.12)
            let second = stroke(b, y: 0.5)
            let strokes: [InkStroke]
            switch data.first {
            case 1: strokes = [first, second]
            case 2: strokes = [stroke(a, y: 0.12, shape: 1), stroke(a, x: 0.15, y: 0.12, shape: 2), second]
            case 3: strokes = [stroke(a, y: 0.75), second]
            case 4: strokes = [second]
            default: strokes = []
            }
            return HandwritingPage(strokes: strokes) { indices in
                let word = indices.count > 1 ? nil : strokes[indices[0]].id == b ? "hiver" : "Été  à Paris"
                return await log.read(indices, result: word)
            }
        }
        let agent = AgentRuntime(
            store: store, settle: 0, render: mask, extract: LocalSample.extract, handwriting: indexer)
        try await store.save(Data([1]), for: page, expecting: 0)
        // No wakeup from the writer. Launch has to discover the saved page.
        await agent.resume()
        let rule = indexer.rule
        try await eventually { try await store.searchHandwriting("ete", rule: rule).matches.count == 1 }
        let original = try #require(try await store.searchHandwriting(" ETE a ", rule: rule).matches.first)
        #expect(original.source.pageNumber == 2)
        #expect(original.source.notebookID == book)
        #expect(original.text == "Été  à Paris")
        #expect(try await store.searchHandwriting("%", rule: rule).matches.isEmpty)
        #expect(try await store.searchHandwriting(" ", rule: rule).matches.isEmpty)
        let winter = try #require(try await store.searchHandwriting("HIV", rule: rule).matches.first)

        for (i, edit) in [UInt8(2), 1, 3, 4, 0].enumerated() {
            let revision = try await store.save(Data([edit]), for: page, expecting: Int64(i + 1))
            #expect(try await store.searchHandwriting("ete", rule: rule).matches.isEmpty)
            await agent.wake()
            try await eventually { try await store.searchHandwriting("hiver", rule: rule).pendingPages == 0 }
            let a = try await store.searchHandwriting("été", rule: rule)
            let b = try await store.searchHandwriting("hiver", rule: rule)
            #expect(a.failedPages == 0)
            #expect(a.matches.count == (edit == 1 || edit == 3 ? 1 : 0))
            if edit == 3 { #expect(try #require(a.matches.first).source.region.y > 0.7) }
            if edit == 0 {
                #expect(b.matches.isEmpty)
            } else {
                #expect(b.matches.map(\.id) == [winter.id])
                #expect(b.matches.first?.source.revision == revision)
            }
        }
        await agent.suspend()
        #expect(await log.calls == [[0], [1], [0, 1], [0], [0]])
        let db = try Connection(url: url)
        #expect(try db.query("SELECT id FROM handwriting_lines") { SQLRow($0).integer(0) }.isEmpty)
        #expect(try await store.studyOverview().analyses.isEmpty)
    }
}

private func claimText(_ store: CanvasStore, rule: String = "v1", at time: Date = baseline) async throws
    -> AnalysisJob
{
    let step = try await store.nextAnalysis(at: time, settle: 0, queue: .handwriting(rule))
    guard case .run(let job) = step else { throw TestError.noJob }
    return job
}

private func item(_ text: String) throws -> RecognizedLine {
    RecognizedLine(line: try #require(lines([stroke(UUID(), y: 0.1)]).first), text: text)
}

@Test func handwritingLeaseArchiveAndEngineUpgradeRejectStaleResults() async throws {
    try await withStudyStore { store, url in
        let book = try #require(try await store.notebooks().first)
        let page = try #require(book.lastPageID)
        try await store.save(Data([1]), for: page, expecting: 0)
        let old = try await claimText(store)
        let reopened = CanvasStore(databaseURL: url)
        try await reopened.setArchived(true, notebook: book.id)
        try await reopened.setArchived(false, notebook: book.id)
        #expect(try await !store.finishHandwriting(old, removed: [], added: [item("late")], at: baseline))
        let next = try await claimText(reopened)
        let expiry = baseline.addingTimeInterval(CanvasStore.leaseDuration)
        #expect(try await !store.finishHandwriting(next, removed: [], added: [], at: expiry))
        let retry = try await claimText(store, at: expiry)
        #expect(retry.attempt == 2)
        #expect(try await store.finishHandwriting(retry, removed: [], added: [item("été")], at: expiry))
        #expect(try await !store.finishHandwriting(retry, removed: [], added: [], at: expiry))
        try await store.setArchived(true, notebook: book.id)
        #expect(try await store.searchHandwriting("ete", rule: "v1").matches.isEmpty)
        try await store.rename(book.id, to: "Renamed")
        try await store.setArchived(false, notebook: book.id)
        #expect(
            try await store.searchHandwriting("ete", rule: "v1").matches.first?.source.notebookTitle
                == "Renamed")
        let v2 = try await claimText(store, rule: "v2", at: expiry)
        #expect(try await store.previousLines(for: v2).isEmpty)
        #expect(try await store.searchHandwriting("ete", rule: "v2").matches.isEmpty)
        let v3 = try await claimText(reopened, rule: "v3", at: expiry)
        #expect(try await !store.finishHandwriting(v2, removed: [], added: [item("late")], at: expiry))
        #expect(try await reopened.finishHandwriting(v3, removed: [], added: [item("neige")], at: expiry))
        #expect(try await store.searchHandwriting("neige", rule: "v3").matches.count == 1)
        #expect(try await store.searchHandwriting("ete", rule: "v1").matches.isEmpty)
    }
}

@Test func handwritingCompletionIsAtomicAndCannotReviveAnOldRevision() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        try await store.save(Data([1]), for: page, expecting: 0)
        let stale = try await claimText(store)
        let other = CanvasStore(databaseURL: url)
        try await other.save(Data([2]), for: page, expecting: 1)
        #expect(try await !store.finishHandwriting(stale, removed: [], added: [item("late")], at: baseline))
        #expect(try await !store.fail(stale, message: "late", at: baseline))
        let current = try await claimText(other)
        let db = try Connection(url: url)
        try db.run(
            """
            CREATE TRIGGER fail_text BEFORE INSERT ON handwriting_lines WHEN NEW.content = 'b'
            BEGIN SELECT RAISE(ABORT, 'incomplete'); END
            """)
        let additions = try [item("a"), item("b")]
        await #expect(throws: (any Error).self) {
            try await other.finishHandwriting(current, removed: [], added: additions, at: baseline)
        }
        #expect(try db.query("SELECT id FROM handwriting_lines") { SQLRow($0).integer(0) }.isEmpty)
        #expect(try await store.searchHandwriting("a", rule: "v1").pendingPages == 1)
        try db.run("DROP TRIGGER fail_text")
        #expect(try await other.finishHandwriting(current, removed: [], added: additions, at: baseline))
        #expect(try await store.searchHandwriting("a", rule: "v1").matches.first?.source.revision == 2)
        #expect(try await store.searchHandwriting("late", rule: "v1").matches.isEmpty)
    }
}

@Test func textFailureBacksOffAndManualRetrySurvivesReopen() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        try await store.save(Data([1]), for: page, expecting: 0)
        var now = baseline
        for _ in 1...3 {
            let job = try await claimText(store, at: now)
            #expect(try await store.fail(job, message: "unavailable", at: now))
            now.addTimeInterval(5)
        }
        let result = try await store.searchHandwriting("missing", rule: "v1")
        #expect(result.pendingPages == 0 && result.failedPages == 1)
        try await store.retryHandwriting()
        let reopened = CanvasStore(databaseURL: url)
        let retry = try await claimText(reopened, at: Date.now.addingTimeInterval(1))
        #expect(retry.attempt == 1)
        #expect(try await reopened.drawing(for: page).data == Data([1]))
    }
}

@Test func upgradeFrom03KeepsInkAndStudyHistoryAndRebuildsOnlyOrdinaryInk() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        try await store.save(Data([7, 8, 9]), for: page, expecting: 0)
        let first = try #require(try await completeSample(store).first)
        try await store.decide(first, as: .accepted, at: baseline)
        let card = try #require(try await store.studyOverview().cards.first)
        try await store.rate(card, grade: .good, eventID: UUID(), at: baseline)
        let before = try await store.studyOverview()
        let books = try await store.notebooks()
        // Recreate a version 2 database with actual 0.3 tables, accepted card, job and review event.
        let db = try Connection(url: url)
        try await store.restoreLegacyStudySchema()
        try db.run("DROP TABLE handwriting_lines")
        try db.run("DROP TABLE handwriting_jobs")
        try db.run("DROP VIEW active_handwriting")
        try db.run("PRAGMA user_version = 2")
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.notebooks() == books)
        #expect(try await reopened.studyOverview() == before)
        let job = try await claimText(reopened)
        #expect(job.pageID == page)
        #expect(job.drawing == Data([7, 8, 9]))
        #expect(try await reopened.finishHandwriting(job, removed: [], added: [item("mot")], at: baseline))
        if case .idle = try await reopened.nextAnalysis(at: baseline, settle: 0, queue: .handwriting("v1")) {
        } else {
            Issue.record("Sample page entered ordinary recognition")
        }
        try await reopened.resetHandwriting(pageID: page)
        #expect(try await reopened.searchHandwriting("mot", rule: "v1").matches.isEmpty)
        #expect(try await reopened.previousLines(for: job).isEmpty)
        let replacement = try await claimText(reopened)
        #expect(replacement.lease != job.lease)
        #expect(try await reopened.studyOverview() == before)
        #expect(try await reopened.drawing(for: page).revision == 1)
        #expect(try await reopened.drawing(for: page).data == job.drawing)
        #expect(try db.query("PRAGMA user_version") { SQLRow($0).integer(0) } == [13])
        #expect(try db.query("PRAGMA foreign_key_check") { SQLRow($0).text(0) }.isEmpty)
    }
}

@Test func handwritingDiscoverySettlesPerPageAndFindsOlderInkOnDemand() async throws {
    try await withStudyStore { store, _ in
        let book = try #require(try await store.notebooks().first)
        let old = try #require(book.lastPageID)
        try await store.save(Data([1]), for: old, expecting: 0)
        let current = try await store.appendPage(to: book.id, paper: .plain)
        try await store.save(Data([2]), for: current, expecting: 0)
        let queue = AnalysisQueue.handwriting("v1")
        for n in 1...3 {
            let now = baseline.addingTimeInterval(Double(n) / 10)
            try await store.save(Data([3]), for: current, expecting: Int64(n))
            let step = try await store.nextAnalysis(
                at: now, settle: 0.8, queue: queue, discovery: n == 1 ? [.resume] : [.page(current)])
            guard case .wait(let until) = step else { throw TestError.noJob }
            // SQLite stores seconds relative to 1970, Date uses 2001. Allow one microsecond for conversion.
            #expect(abs(until.timeIntervalSince(now) - 0.8) < 0.000001)
        }
        let time = baseline.addingTimeInterval(2)
        let step = try await store.nextAnalysis(at: time, settle: 0, queue: queue, discovery: [])
        guard case .run(let job) = step else { throw TestError.noJob }
        #expect(job.pageID == current && job.revision == 4)
        try await store.finishHandwriting(job, removed: [], added: [item("now")], at: time)
        let idle = try await store.nextAnalysis(at: time, settle: 0, queue: queue, discovery: [.resume])
        if case .idle = idle {} else { Issue.record("Unopened older ink should wait for search") }
        let missing = try await claimText(store, at: time)
        #expect(missing.pageID == old)
        #expect(try await store.drawing(for: old).revision == 1)
    }
}

private actor RecognitionGate {
    private var waiter: CheckedContinuation<Void, Never>?
    var waiting: Bool { waiter != nil }
    private(set) var revisions = [UInt8]()

    func read(_ n: UInt8) async -> String {
        revisions.append(n)
        if n == 1 { await withCheckedContinuation { waiter = $0 } }
        return "r\(n)"
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }
}

@Test func saveWhileRecognizingCoalescesNewRevisionsAndKeepsStudyAvailable() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let gate = RecognitionGate()
        let id = UUID()
        let indexer = HandwritingIndexer(version: "test") { data in
            let n = data[0]
            return HandwritingPage(strokes: [stroke(id, y: 0.2, shape: n)]) { _ in await gate.read(n) }
        }
        let agent = AgentRuntime(
            store: store, settle: 0, render: mask, extract: LocalSample.extract, handwriting: indexer)
        try await store.save(Data([1]), for: page, expecting: 0)
        await agent.resume()
        try await eventually { await gate.waiting }
        do {
            try await store.save(Data([2]), for: page, expecting: 1)
            await agent.requestHandwriting(pageID: page)
            try await store.save(Data([3]), for: page, expecting: 2)
            await agent.requestHandwriting(pageID: page)
            let questions = try await completeSample(store)
            #expect(questions.count == 2)
            #expect(try await store.searchHandwriting("r", rule: indexer.rule).matches.isEmpty)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        try await eventually {
            try await store.searchHandwriting("r3", rule: indexer.rule).matches.count == 1
        }
        await agent.suspend()
        #expect(await gate.revisions == [1, 3])
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.searchHandwriting("r", rule: indexer.rule).matches.map(\.text) == ["r3"])
        #expect(try await reopened.studyOverview().suggestions.count == 2)
    }
}
