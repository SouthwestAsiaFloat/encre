import Foundation
import Testing

@testable import EncreCore

private actor EditCounter {
    var recognized = 0
    var digests = 0
    func ink() { recognized += 1 }
    func describe() { digests += 1 }
}

/// Run unchanged on 0.6 and 0.6.1. Synthetic committed drawing bytes, real queues and temporary SQLite.
@Test func outlineEditScope() async throws {
    try await withStudyStore { store, url in
        let book = try await store.createNotebook(title: "Edit", paper: .plain)
        for _ in 1..<9 { _ = try await store.appendPage(to: book, paper: .plain) }
        let pages = try await store.pages(in: book)
        let counter = EditCounter()
        let strokeID = UUID()
        let handwriting = HandwritingIndexer(version: "edit") { data in
            let value = String(decoding: data, as: UTF8.self)
            let moved = value.first == ">"
            let box = PageRegion(x: 0.1, y: moved ? 0.7 : 0.1, width: 0.65, height: 0.03)!
            let strokes = value == "-" ? [] : [InkStroke(id: strokeID, region: box, geometry: data)]
            return HandwritingPage(strokes: strokes) { _ in
                await counter.ink()
                return moved ? String(value.dropFirst()) : value
            }
        }
        let runtime = AgentRuntime(
            store: store, settle: 0, render: mask, extract: { _, _ in [] },
            handwriting: handwriting,
            outline: PageIndexer { _ in
                await counter.describe()
                return nil
            })
        let version = try #require(runtime.outlineVersion)
        let headings = [
            "Optics", "Piano", "Oceans", "Rainfall", "Waterfall", "Gravity",
            "Gravity waves", "Sculpture", "Waterfall mist",
        ]
        for (page, heading) in zip(pages, headings) {
            try await store.save(Data(heading.utf8), for: page.id, expecting: 0)
        }
        func read() async throws -> NotebookOutline {
            try await store.outline(notebookID: book, version: version)
        }
        await runtime.resume()
        try await eventually { try await read().pages.allSatisfy { $0.state == .ready } }
        let before = try await read()
        #expect(await counter.recognized == 9)
        #expect(await counter.digests == 9)
        #expect(before.related(to: before.pages[4]).map(\.page.number) == [9])

        func change(_ value: String, from revision: Int64) async throws -> NotebookOutline {
            await runtime.suspend()
            try await store.save(Data(value.utf8), for: pages[4].id, expecting: revision)
            let interim = try await read()
            #expect(interim.pages[4].source == nil && interim.pages[4].digest == nil)
            #expect(interim.related(to: before.pages[4]).isEmpty)
            await runtime.resume()
            try await eventually {
                let current = try await read().pages[4]
                return current.revision == revision + 1
                    && current.state == (value == "-" ? .unreadable : .ready)
            }
            let updated = try await read()
            #expect(updated.pages.filter { $0.number != 5 } == before.pages.filter { $0.number != 5 })
            return updated
        }

        let changed = try await change("Gravity field", from: 1)
        #expect(await counter.recognized == 10)
        #expect(await counter.digests == 10)
        #expect(changed.related(to: changed.pages[4]).map(\.page.number) == [6, 7])
        #expect(changed.matching("Waterfall").map(\.number) == [9])
        let moved = try await change(">Gravity field", from: 2)
        #expect(await counter.recognized == 11)
        #expect(await counter.digests == 11)
        #expect(moved.pages[4].source?.region != changed.pages[4].source?.region)
        #expect(moved.pages[4].source?.revision == 3)
        let erased = try await change("-", from: 3)
        await runtime.suspend()
        #expect(await counter.recognized == 11)
        #expect(await counter.digests == 11)
        #expect(erased.related(to: moved.pages[4]).isEmpty)
        let reopened = try await CanvasStore(databaseURL: url).outline(
            notebookID: book, version: version)
        #expect(reopened.pages == erased.pages && reopened.matching("field").isEmpty)
    }
}

@Test func build5DigestWithoutLineEvidenceIsReindexedWithoutLosingManualEdits() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "自造", original: Data([1]), pageCount: 1)
        try await store.setFullOutline(true, notebookID: book)
        let page = try #require(try await store.pages(in: book).first)
        try await store.setChapter(.start, at: page.id, title: "自定义章节")
        let old = AnalysisQueue.outline("outline-2/local/2/no-ink", handwriting: nil)
        guard case .run(let job) = try await store.nextAnalysis(at: baseline, settle: 0, queue: old)
        else { throw TestError.noJob }
        let part = Fragment("观察记录", at: PageRegion(x: 0.1, y: 0.2, width: 0.4, height: 0.03)!)
        let digest = try #require(
            await PageIndexer().digest(
                ink: [],
                printLayout: PrintLayout(words: [part], scanned: false)))
        try await store.finishOutline(job, digest: digest, at: baseline)
        let db = try Connection(url: url)
        var legacy = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(digest))
                as? [String: Any])
        legacy.removeValue(forKey: "evidence")
        try db.run(
            "UPDATE outline_jobs SET digest=? WHERE page=?",
            [.blob(try JSONSerialization.data(withJSONObject: legacy)), .integer(page.id)])
        let current = OutlineVersion(indexer: PageIndexer(), parser: 2, handwriting: nil)
        let interim = try await store.outline(notebookID: book, version: current)
        #expect(interim.pages[0].state == .processing && interim.pages[0].source == nil)
        guard
            case .run(let fresh) = try await store.nextAnalysis(
                at: baseline, settle: 0,
                queue: .outline(current.rule, handwriting: nil))
        else { throw TestError.noJob }
        #expect(try await store.finishOutline(fresh, digest: digest, at: baseline))
        let updated = try await store.outline(notebookID: book, version: current)
        #expect(updated.chapters[0].title == "自定义章节")
        #expect(updated.pages[0].digest?.evidence.first?.fragment == part)
        #expect(try await store.pdfOriginal(page: page.id) == Data([1]))
    }
}
