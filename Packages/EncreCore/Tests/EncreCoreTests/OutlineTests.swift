import Foundation
import Testing

@testable import EncreCore

private func fragment(_ text: String, y: Double = 0.1, height: Double = 0.04) -> Fragment {
    Fragment(text, at: PageRegion(x: 0.1, y: y, width: 0.7, height: height)!)
}

private actor Calls {
    var values = [String]()
    func record(_ value: String) { values.append(value) }
}

private func outlineRuntime(_ store: CanvasStore, calls: Calls) -> AgentRuntime {
    let ink = HandwritingIndexer(version: "test") { data in
        let value = String(decoding: data, as: UTF8.self)
        let strokes =
            value == "-"
            ? []
            : [
                InkStroke(id: UUID(), region: fragment(value).region, geometry: data)
            ]
        return HandwritingPage(strokes: strokes) { _ in value }
    }
    let indexer = PageIndexer { lines in
        if let first = lines.first { await calls.record(first) }
        return nil
    }
    return AgentRuntime(
        store: store, settle: 0, render: mask, extract: { _, _ in [] }, handwriting: ink,
        outline: indexer)
}

@Test func pageDigestKeepsInkAlongsidePrintAndRejectsUngroundedProposals() async throws {
    let note = fragment("重要批注", y: 0.6)
    let title = fragment("La lumière et les plantes")
    let support = fragment("Les feuilles absorbent la lumière.", y: 0.2, height: 0.02)
    let layout = PrintLayout(words: [support, title, fragment("12", y: 0.01)], scanned: true)
    let local = try #require(await PageIndexer().digest(ink: [note], printLayout: layout))
    #expect(local.anchor == title)
    #expect(local.origin == .scan)
    #expect(local.summary.contains(note.text) && local.summary.contains(support.text))
    #expect(local.keywords.contains("lumière"))
    #expect(!local.modelAssisted)
    let bad = PageIndexer { _ in
        OutlineSuggestion(
            title: "Invented", summary: "Invented text", quote: "no match", keywords: ["lumière"])
    }
    #expect(await bad.digest(ink: [note], printLayout: layout) == local)
    let unavailable = PageIndexer { _ in throw TestError.noJob }
    #expect(await unavailable.digest(ink: [note], printLayout: layout) == local)
    let supported = PageIndexer { lines in
        #expect(lines.contains(note.text))
        return OutlineSuggestion(
            title: "Les plantes", summary: "La feuille absorbe la lumière.",
            quote: support.text, keywords: ["feuilles", "océan", "Feuilles"])
    }
    let suggested = try #require(await supported.digest(ink: [note], printLayout: layout))
    #expect(suggested.modelAssisted && suggested.anchor == support)
    #expect(suggested.keywords.first == "feuilles")
    #expect(!suggested.keywords.contains("océan"))
    #expect(await supported.digest(ink: [], printLayout: nil) == nil)
}

@Test func notebookTopicsUseReadingOrderAndOnlyInvalidateTheChangedPage() async throws {
    try await withStudyStore { store, url in
        let book = try await store.createNotebook(title: "Cours", paper: .plain)
        let first = try #require(try await store.pages(in: book).first?.id)
        _ = try await store.createNotebook(title: "Unrelated", paper: .dots)
        let second = try await store.appendPage(to: book, paper: .dots)
        let third = try await store.appendPage(to: book, paper: .dots)
        let fourth = try await store.appendPage(to: book, paper: .dots)
        _ = try await store.appendPage(to: book, paper: .dots)
        let titles = [
            "Photosynthèse et lumière", "Photosynthèse et énergie", "Roches volcaniques",
            "Photosynthèse sous-marine",
        ]
        for (id, value) in zip([first, second, third, fourth], titles) {
            try await store.save(Data(value.utf8), for: id, expecting: 0)
        }
        let calls = Calls()
        let runtime = outlineRuntime(store, calls: calls)
        let version = try #require(runtime.outlineVersion)
        await runtime.resume()
        try await eventually {
            try await store.outline(notebookID: book, version: version).pages.filter {
                $0.state == .ready
            }.count == 4
        }
        await runtime.suspend()
        let before = try await store.outline(notebookID: book, version: version)
        #expect(before.chapters.map(\.lastNumber) == [2, 3, 4, 5])
        #expect(before.chapters.first?.title == "Photosynthèse")
        #expect(before.matching("photosynthese").map(\.number) == [1, 2, 4])
        #expect(before.related(to: before.pages[0]).map(\.page.number) == [2, 4])
        #expect(before.pages[1].source?.pageNumber == 2)
        #expect(before.pages.last?.state == .empty)
        #expect(await calls.values == titles)
        try await store.save(Data("Roches magmatiques".utf8), for: second, expecting: 1)
        let invalidated = try await store.outline(notebookID: book, version: version)
        #expect(invalidated.pages[1].state == .processing && invalidated.pages[1].source == nil)
        #expect(invalidated.matching("énergie").isEmpty)
        #expect(invalidated.related(to: before.pages[1]).isEmpty)
        let reopened = CanvasStore(databaseURL: url)
        let resumed = outlineRuntime(reopened, calls: calls)
        await resumed.resume()
        try await eventually {
            try await reopened.outline(notebookID: book, version: version).pages[1].state == .ready
        }
        let after = try await reopened.outline(notebookID: book, version: version)
        #expect(after.chapters.map(\.lastNumber) == [1, 3, 4, 5])
        #expect(after.related(to: after.pages[0]).map(\.id) == [fourth])
        #expect(await calls.values == titles + ["Roches magmatiques"])
        try await reopened.save(Data("-".utf8), for: first, expecting: 1)
        await resumed.requestHandwriting(pageID: first)
        try await eventually {
            try await reopened.outline(notebookID: book, version: version).pages[0].state == .unreadable
        }
        await resumed.suspend()
        #expect(
            try await reopened.outline(notebookID: book, version: version).matching("lumiere").isEmpty)
    }
}

@Test func fullPDFOptInReusesLayoutsAndNeverMakesCards() async throws {
    try await withStudyStore { store, url in
        let bytes = Data([4, 5])
        let book = try await store.importPDF(title: "Cours", original: bytes, pageCount: 3)
        let other = try await store.importPDF(title: "Other", original: Data([9]), pageCount: 1)
        let reads = Calls()
        let engine = LearningEngine(
            parser: 1, geometry: { _ in throw TestError.noJob },
            read: { pdf, page in
                #expect(pdf == bytes)
                await reads.record(String(page))
                return PrintLayout(
                    words: [fragment(["Planètes telluriques", "Planètes gazeuses", "Galaxies"][page])],
                    scanned: page == 1)
            },
            propose: { _ in
                Issue.record("Reading a table of contents must never trigger a question proposal")
                return nil
            })
        let runtime = AgentRuntime(
            store: store, settle: 0, render: mask, extract: { _, _ in [] },
            learning: engine, outline: PageIndexer())
        let version = try #require(runtime.outlineVersion)
        let pages = try await store.pages(in: book)
        #expect(
            try await store.outline(notebookID: book, version: version).pages.allSatisfy {
                $0.state == .excluded
            })
        try await store.setFullOutline(true, notebookID: book)
        await runtime.resume()
        try await eventually {
            try await store.outline(notebookID: book, version: version).pages.allSatisfy {
                $0.state == .ready
            }
        }
        let outline = try await store.outline(notebookID: book, version: version)
        #expect(outline.includesUnmarked)
        #expect(outline.pages[1].digest?.origin == .scan)
        #expect(outline.chapters.map(\.lastNumber) == [2, 3])
        #expect(
            try await store.outline(notebookID: other, version: version).pages.first?.state == .excluded)
        await #expect(throws: StorageError.self) { try await store.setChapter(.join, at: pages[0].id) }
        try await store.setChapter(.start, at: pages[1].id, title: "   第二  章  ")
        try await store.setChapter(.join, at: pages[2].id)
        try await store.rebuildOutline(notebookID: book, failedOnly: false)
        await runtime.requestOutline(notebookID: book)
        try await eventually {
            try await store.outline(notebookID: book, version: version).pages.allSatisfy {
                $0.state == .ready
            }
        }
        await runtime.suspend()
        let reopened = CanvasStore(databaseURL: url)
        let edited = try await reopened.outline(notebookID: book, version: version)
        #expect(edited.matching("第二 章").map(\.number) == [2, 3])
        #expect(edited.chapters.map(\.lastNumber) == [1, 3])
        #expect(await reads.values == ["0", "1", "2"])
        let db = try Connection(url: url)
        #expect(try db.query("SELECT page FROM learning_pages") { _ in 1 }.isEmpty)
        #expect(try db.query("SELECT page FROM learning_jobs") { _ in 1 }.isEmpty)
        #expect(try await reopened.studyOverview().suggestions.isEmpty)
        try await reopened.setChapter(.automatic, at: pages[1].id)
        try await reopened.setChapter(.automatic, at: pages[2].id)
        #expect(
            try await reopened.outline(notebookID: book, version: version).chapters == outline.chapters)
        try await reopened.setFullOutline(false, notebookID: book)
        let excluded = try await reopened.outline(notebookID: book, version: version)
        #expect(excluded.topics.isEmpty && excluded.pages.allSatisfy { $0.state == .excluded })
    }
}

@Test func migrating05PreservesScoredCardPDFAndInk() async throws {
    try await withStudyStore { store, url in
        let sample = try await completeSample(store)
        try await store.decide(sample[0], as: .accepted, at: baseline)
        let card = try #require(try await store.studyOverview().cards.first)
        let event = UUID()
        let due = try await store.rate(card, grade: .easy, eventID: event, at: baseline)
        let pdf = Data([0, 4, 9])
        let book = try await store.importPDF(title: "Notes", original: pdf, pageCount: 2)
        let page = try #require(try await store.pages(in: book).first)
        let ink = Data([4, 7])
        try await store.save(ink, for: page.id, expecting: 0)
        let before = try await store.studyOverview()
        try await store.restore05Schema()
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.studyOverview() == before)
        #expect(try await reopened.rate(card, grade: .easy, eventID: event, at: baseline) == due)
        #expect(try await reopened.drawing(for: page.id).data == ink)
        #expect(try await reopened.pdfOriginal(page: page.id) == pdf)
        let version = OutlineVersion(indexer: PageIndexer(), parser: 1, handwriting: nil)
        let sampleBook = sample[0].source.notebookID
        #expect(
            try await reopened.outline(notebookID: sampleBook, version: version).pages[0].state == .sample
        )
        #expect(
            try await reopened.outline(notebookID: book, version: version).pages.map(\.state) == [
                .processing, .excluded,
            ])
        let db = try Connection(url: url)
        #expect(try db.query("PRAGMA user_version") { SQLRow($0).integer(0) } == [13])
        #expect(try db.query("PRAGMA foreign_key_check") { _ in 1 }.isEmpty)
    }
}

@Test func oldOutlineLeasesCannotPublishAfterEditsArchivalOrOptOut() async throws {
    try await withStudyStore { store, _ in
        let book = try await store.importPDF(title: "A", original: Data([4]), pageCount: 1)
        let version = OutlineVersion(indexer: PageIndexer(), parser: 1, handwriting: nil)
        let queue = AnalysisQueue.outline(version.rule, handwriting: nil)
        func take() async throws -> AnalysisJob {
            let step = try await store.nextAnalysis(at: baseline, settle: 0, queue: queue)
            guard case .run(let job) = step else { throw TestError.noJob }
            return job
        }
        try await store.setFullOutline(true, notebookID: book)
        let original = try await take()
        try await store.setFullOutline(false, notebookID: book)
        #expect(try await !store.finishOutline(original, digest: nil, at: baseline))
        try await store.setFullOutline(true, notebookID: book)
        let pending = try await take()
        try await store.save(Data([1]), for: pending.pageID, expecting: 0)
        #expect(try await !store.finishOutline(pending, digest: nil, at: baseline))
        let updated = try await take()
        try await store.setArchived(true, notebook: book)
        try await store.setArchived(false, notebook: book)
        #expect(try await !store.finishOutline(updated, digest: nil, at: baseline))
        let last = try await take()
        #expect(try await store.finishOutline(last, digest: nil, at: baseline))
        #expect(
            try await store.outline(notebookID: book, version: version).pages[0].state == .unreadable)
    }
}

@Test func retryOnlyRepairsDamagedOrFailedRecordsAndKeepsUnreadablePages() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "Index", original: Data([1]), pageCount: 3)
        let version = OutlineVersion(indexer: PageIndexer(), parser: 1, handwriting: nil)
        let queue = AnalysisQueue.outline(version.rule, handwriting: nil)
        try await store.setFullOutline(true, notebookID: book)
        let pages = try await store.pages(in: book)
        let readable = try #require(
            await PageIndexer().digest(ink: [fragment("Hydrographie")], printLayout: nil))
        for page in pages {
            guard case .run(let job) = try await store.nextAnalysis(at: baseline, settle: 0, queue: queue)
            else { throw TestError.noJob }
            #expect(job.pageID == page.id)
            if page.id == pages[2].id {
                for i in 0..<3 {
                    let time = baseline.addingTimeInterval(Double(i * 5))
                    let attempt: AnalysisJob
                    if i == 0 {
                        attempt = job
                    } else if case .run(let next) = try await store.nextAnalysis(
                        at: time, settle: 0, queue: queue)
                    {
                        attempt = next
                    } else {
                        throw TestError.noJob
                    }
                    #expect(try await store.fail(attempt, message: "offline reader", at: time))
                }
            } else {
                #expect(
                    try await store.finishOutline(
                        job, digest: page.id == pages[0].id ? nil : readable, at: baseline))
            }
        }
        let db = try Connection(url: url)
        try db.run(
            "UPDATE outline_jobs SET digest=? WHERE page=?", [.blob(Data("{}".utf8)), .integer(pages[1].id)])
        let broken = try await store.outline(notebookID: book, version: version)
        #expect(broken.pages.map(\.state) == [.unreadable, .failed, .failed])
        try await store.rebuildOutline(notebookID: book, failedOnly: true)
        for page in pages.dropFirst() {
            guard case .run(let retry) = try await store.nextAnalysis(at: baseline, settle: 0, queue: queue)
            else { throw TestError.noJob }
            #expect(retry.pageID == page.id && retry.attempt == 1)
            #expect(try await store.finishOutline(retry, digest: readable, at: baseline))
        }
        let fixed = try await store.outline(notebookID: book, version: version)
        #expect(fixed.pages.map(\.state) == [.unreadable, .ready, .ready])
    }
}

@Test func outlineWaitsForExactInkRuleAndManualRecognitionInvalidatesItsLease() async throws {
    try await withStudyStore { store, _ in
        let book = try await store.createNotebook(title: "笔记", paper: .plain)
        let page = try #require(try await store.pages(in: book).first?.id)
        try await store.save(Data([1]), for: page, expecting: 0)
        let disabled = OutlineVersion(indexer: PageIndexer(), parser: 1, handwriting: nil)
        #expect(try await store.outline(notebookID: book, version: disabled).pages[0].state == .unsupported)
        let queue = AnalysisQueue.outline("v1", handwriting: "new")
        for rule in ["old", "new"] {
            guard case .idle = try await store.nextAnalysis(at: baseline, settle: 0, queue: queue)
            else {
                Issue.record("Missing handwriting must neither spin nor claim")
                return
            }
            guard
                case .run(let job) = try await store.nextAnalysis(
                    at: baseline, settle: 0, queue: .handwriting(rule))
            else { throw TestError.noJob }
            try await store.finishHandwriting(job, removed: [], added: [], at: baseline)
        }
        guard case .run(let current) = try await store.nextAnalysis(at: baseline, settle: 0, queue: queue)
        else { throw TestError.noJob }
        #expect(current.drawing.isEmpty)
        try await store.resetHandwriting(pageID: page)
        #expect(try await !store.finishOutline(current, digest: nil, at: baseline))
    }
}

@Test func densePagesKeepHandwritingAndDoNotUseRunningHeadersOrPartialWords() async throws {
    let top = fragment("Unit 1 • Lesson 3", y: 0.01, height: 0.06)
    let title = fragment("Cartography", y: 0.09, height: 0.03)
    let lines = (0..<62).map { i in
        fragment(
            "Observation \(i) " + String(repeating: "measurement ", count: 6),
            y: 0.15 + Double(i) * 0.012, height: 0.01)
    }
    let book = PrintLayout(words: [top, title] + lines, scanned: true)
    let note = fragment("比例尺", y: 0.97, height: 0.02)
    let indexer = PageIndexer { input in
        #expect(input.count <= 40 && input.joined().count <= 2200)
        #expect(input.contains(note.text))
        return OutlineSuggestion(
            title: "Art", summary: "Unsupported topic", quote: title.text, keywords: ["art"])
    }
    let result = try #require(await indexer.digest(ink: [note], printLayout: book))
    #expect(result.anchor == title && !result.modelAssisted)
    #expect(result.summary.contains(note.text))
    #expect(OutlineTopics.contains("art", in: "cartography and art"))
    #expect(!OutlineTopics.contains("art", in: "cartography"))
    #expect(OutlineTopics.contains("地理", in: "世界地理"))
}

@Test func outlineReadsThroughShortWordGapsButKeepsAdjacentColumnsSeparate() {
    func word(_ text: String, x: Double, width: Double, height: Double) -> Fragment {
        Fragment(text, at: PageRegion(x: x, y: 0.23 - height, width: width, height: height)!)
    }
    let page = PrintLayout(
        words: [
            word("Le basalte provient", x: 0.10, width: 0.24, height: 0.017),
            word("du", x: 0.365, width: 0.015, height: 0.012),
            word("refroidissement", x: 0.4, width: 0.19, height: 0.017),
            word("Other column", x: 0.68, width: 0.22, height: 0.017),
        ], scanned: false)
    let lines = MarkGrouping(page).printedLines
    #expect(lines.map(\.text) == ["Le basalte provient du refroidissement", "Other column"])
}
