import Foundation
import Testing

@testable import EncreCore

private func sheet(
    _ number: Int, _ title: String, _ body: String, height: Double = 0.03, revision: Int64 = 1,
    boundary: ChapterBoundary = .automatic, name: String? = nil
) async throws -> OutlinePage {
    func line(_ text: String, _ y: Double, _ h: Double) -> Fragment {
        Fragment(text, at: PageRegion(x: 0.1, y: y, width: 0.8, height: h)!)
    }
    let words = [line(title, 0.1, height), line(body, 0.35, 0.018)]
    let digest = try #require(
        await PageIndexer().digest(ink: [], printLayout: PrintLayout(words: words, scanned: false)))
    let id = Int64(number * 11)
    let source = SourceLocation(
        notebookID: 1, notebookTitle: "Sheets", pageID: id, pageNumber: number, revision: revision,
        currentRevision: revision, region: digest.anchor.region)
    return OutlinePage(
        id: id, number: number, revision: revision, state: .ready, digest: digest,
        isPDF: true, boundary: boundary, chapterName: name, source: source)
}

@Test func chapterPlanUsesRelativeHeadingAndRespectsLocalOverrides() async throws {
    let repeated = "Maritime navigation continues along the coastline."
    var pages = [OutlinePage]()
    for n in 1...6 {
        pages.append(
            try await sheet(n, "Maritime navigation \(n)", repeated, height: n == 4 ? 0.06 : 0.03))
    }
    var plan = ChapterPlan()
    func result() -> NotebookOutline {
        OutlineTopics.build(book: 1, pages: pages, includesUnmarked: true, plan: &plan)
    }
    let automatic = result()
    #expect(automatic.chapters.map(\.lastNumber) == [3, 6])
    #expect(automatic.chapters.first?.example?.number == 2)
    #expect(automatic.related(to: pages[2]).contains { $0.id == pages[3].id })
    pages[3] = try await sheet(4, "Maritime navigation 4", repeated, height: 0.06, boundary: .join)
    pages[1] = try await sheet(2, "Maritime navigation 2", repeated, boundary: .start, name: "My notes")
    let manual = result()
    #expect(manual.chapters.map(\.lastNumber) == [1, 6])
    #expect(manual.chapters.last?.title == "My notes")
    #expect(plan.rebuiltPages == 0 && plan.comparedPairs == 0)
}

@Test func chapterPlanDropsRecurringHeadersAndInvalidatesOtherAffectedPages() async throws {
    var pages = [OutlinePage]()
    for (i, title) in ["Cahier Bleu", "CAHIER BLEU", "Cahier bleu"].enumerated() {
        pages.append(try await sheet(i + 1, title, "Observation du mouvement \(i)"))
    }
    var plan = ChapterPlan()
    let prior = OutlineTopics.build(book: 1, pages: pages, includesUnmarked: true, plan: &plan)
    #expect(prior.pages.allSatisfy { $0.source?.region.y == 0.35 })
    #expect(prior.pages.allSatisfy { $0.digest?.title.contains("Observation") == true })
    pages[1] = try await sheet(2, "Les échelles", "Comparer les distances", revision: 2)
    let after = OutlineTopics.build(book: 1, pages: pages, includesUnmarked: true, plan: &plan)
    #expect(plan.rebuiltPages == 3)
    #expect(after.pages.allSatisfy { $0.source?.region.y == 0.1 })
    #expect(after.pages[0].digest?.title == "Cahier Bleu")
    #expect(after.pages[1].location(of: try #require(prior.pages[1].digest?.evidence.first)) == nil)
}

@Test func chapterPlanSparseReflowMatchesColdReadAndBreaksAtPendingPages() async throws {
    var pages = [OutlinePage]()
    // Use distinct alphabetic tokens with a weak recurring context per block.
    for i in 0..<48 {
        let unique = String(UnicodeScalar(0x4e30 + i)!)
        let context = ["ice", "sky", "oak", "dew", "sea", "sun"][i / 8]
        pages.append(try await sheet(i + 1, "页\(unique)", "\(unique) \(context) \(i)"))
    }
    var plan = ChapterPlan()
    func result() -> NotebookOutline {
        OutlineTopics.build(book: 1, pages: pages, includesUnmarked: true, plan: &plan)
    }
    let first = result()
    #expect(plan.rebuiltPages == 48 && plan.comparedPairs == 47)
    #expect(first.chapters.map(\.lastNumber) == [8, 16, 24, 32, 40, 48])
    let old = try #require(DeepSeekSelection(first, range: 16...18))
    pages[16] = try await sheet(17, "修订", "ice and rain", revision: 2)
    let updated = result()
    #expect(plan.rebuiltPages == 1 && plan.comparedPairs == 2)
    #expect(!old.isCurrent(in: updated))
    #expect(
        updated.chapters == OutlineTopics.build(book: 1, pages: pages, includesUnmarked: true).chapters)
    let revised = pages[16]
    pages[16] = OutlinePage(
        id: revised.id, number: 17, revision: 3, state: .processing, digest: nil, isPDF: true,
        boundary: .automatic, chapterName: nil, source: nil)
    let waiting = result()
    #expect(waiting.matching("rain").isEmpty)
    #expect(waiting.chapters.contains { $0.first.number == 17 && $0.lastNumber == 17 })
    #expect(waiting.related(to: revised).isEmpty)
    pages[16] = try await sheet(17, "重写", "sky and clouds", revision: 3)
    #expect(
        result().chapters == OutlineTopics.build(book: 1, pages: pages, includesUnmarked: true).chapters)
    #expect(plan.rebuiltPages == 1 && plan.comparedPairs == 2)
}

@Test func chapterPlanReusesBuildSixRowsAndSearchJumpsToEvidence() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "Book", original: Data([9]), pageCount: 3)
        let pages = try await store.pages(in: book)
        try await store.setFullOutline(true, notebookID: book)
        try await store.setChapter(.start, at: pages[0].id, title: "Salt")
        for page in pages.dropFirst() { try await store.setChapter(.join, at: page.id) }
        let rule = "outline-3/reading-1/2/no-ink"
        let queue = AnalysisQueue.outline(rule, handwriting: nil)
        for _ in pages {
            guard
                case .run(let job) = try await store.nextAnalysis(at: baseline, settle: 0, queue: queue)
            else { throw TestError.noJob }
            let body =
                job.pageID == pages.last?.id ? "Salt dissolves in water" : "Observation of crystals"
            let digest = try await sheet(1, "Vessel", body).digest
            #expect(try await store.finishOutline(job, digest: digest, at: baseline))
        }
        let db = try Connection(url: url)
        func rows() throws -> [Data] {
            try db.query("SELECT digest FROM outline_jobs ORDER BY page") { SQLRow($0).data(0) }
        }
        let original = try rows()
        let current = OutlineVersion(
            indexer: PageIndexer(version: "reading-1"), parser: 2, handwriting: nil)
        #expect(current.rule == rule)
        let reopened = CanvasStore(databaseURL: url)
        let ready = try await reopened.outline(notebookID: book, version: current)
        #expect(ready.chapters.map(\.title) == ["Salt"])
        #expect(ready.pages.allSatisfy { $0.state == .ready })
        #expect(ready.matching("salt").map(\.number) == [3, 1, 2])
        let match = try #require(ready.pages.last)
        let evidence = try #require(match.matchingLine("SALT"))
        let location = try #require(match.location(of: evidence))
        #expect(location.region.y == 0.35 && location.pageID == pages.last?.id && location.isCurrent)
        #expect(try rows() == original)
        let incompatible = OutlineVersion(
            indexer: PageIndexer(version: "other"), parser: 2, handwriting: nil)
        let pending = try await reopened.outline(notebookID: book, version: incompatible)
        #expect(pending.pages.allSatisfy { $0.digest == nil && $0.source == nil })
        #expect(pending.chapters.first?.title == "Salt")
        #expect(try await reopened.outline(notebookID: book, version: current).pages == ready.pages)
        try await reopened.rebuildOutline(notebookID: book, failedOnly: false)
        let stale = try await reopened.outline(notebookID: book, version: current)
        #expect(stale.pages.allSatisfy { $0.state == .processing && $0.source == nil })
        #expect(stale.chapters.first?.title == "Salt")
    }
}
