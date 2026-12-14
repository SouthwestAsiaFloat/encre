import Foundation
import Testing

@testable import EncreCore

private func indexed(_ rows: [String]) async -> NotebookOutline {
    await OutlineBook(name: "Concordance", starts: [], clusters: [], pages: rows).indexed()
}

@Test func distantExpressionsNeedACurrentComparisonAndAllowBothDirections() async throws {
    let rows =
        ["Black tide|Une marée noire recouvre la baie.", "Lexique|Marée noire = oil spill"]
        + Array(repeating: "", count: 10) + ["Clean-up|An oil spill threatens the wetlands."]
    let outline = await indexed(rows)
    let first = outline.pages[0]
    let last = outline.pages[12]
    let forward = try #require(outline.related(to: first).first { $0.id == last.id })
    let reverse = try #require(outline.related(to: last).first { $0.id == first.id })
    #expect(forward.reason == .expression)
    #expect(forward.sourceEvidence == reverse.evidence)
    #expect(forward.evidence == reverse.sourceEvidence)
    let comparison = try #require(forward.expression)
    #expect(comparison.page.number == 2 && comparison.line.text == "Marée noire = oil spill")
    #expect(comparison.page.location(of: comparison.line)?.region == comparison.line.fragment.region)
    #expect(last.location(of: reverse.sourceEvidence)?.pageNumber == 13)
    #expect(first.location(of: forward.sourceEvidence)?.pageNumber == 1)
    let hit = try #require(outline.search("maree noire").first { $0.id == last.id })
    #expect(hit.line == forward.evidence)
    #expect(outline.search("oil spill").contains { $0.id == first.id })

    let chain = await indexed(["Orion", "Orion (nebula)", "nebula = cloud", "cloud"])
    #expect(!chain.related(to: chain.pages[0]).contains { $0.page.number == 4 })
}

@Test func editingTheOnlyComparisonInvalidatesBothUntouchedEndpoints() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "Dictionary", original: Data([1]), pageCount: 4)
        try await store.setFullOutline(true, notebookID: book)
        let pages = try await store.pages(in: book)
        let rule = OutlineVersion(indexer: PageIndexer(), parser: 1, handwriting: nil)
        let queue = AnalysisQueue.outline(rule.rule, handwriting: nil)
        let sample = await indexed(["Erosion", "Érosion = 风化侵蚀", "Music", "风化侵蚀"])
        func take() async throws -> AnalysisJob {
            guard case .run(let job) = try await store.nextAnalysis(at: baseline, settle: 0, queue: queue)
            else { throw TestError.noJob }
            return job
        }
        func read() async throws -> NotebookOutline {
            try await store.outline(notebookID: book, version: rule)
        }
        for _ in pages {
            let job = try await take()
            let i = try #require(pages.firstIndex { $0.id == job.pageID })
            #expect(try await store.finishOutline(job, digest: sample.pages[i].digest, at: baseline))
        }
        try await store.setChapter(.start, at: pages[3].id, title: "End")
        let prior = try await read()
        #expect(prior.related(to: prior.pages[0]).contains { $0.page.id == pages[3].id })
        try await store.save(Data([1]), for: pages[1].id, expecting: 0)
        let late = try await take()
        let waiting = try await read()
        #expect(waiting.pages[1].state == .processing)
        #expect(waiting.related(to: prior.pages[0]).isEmpty)
        #expect(waiting.related(to: prior.pages[1]).isEmpty)
        try await store.save(Data([2]), for: pages[1].id, expecting: 1)
        #expect(try await !store.finishOutline(late, digest: sample.pages[1].digest, at: baseline))
        let next = try await take()
        let replacement = await indexed(["Exhibition"])
        #expect(try await store.finishOutline(next, digest: replacement.pages[0].digest, at: baseline))
        let revised = try await read()
        let cold = try await CanvasStore(databaseURL: url).outline(notebookID: book, version: rule)
        #expect(revised.pages == cold.pages && revised.chapters == cold.chapters)
        #expect(revised.chapters.last?.title == "End")
        #expect(revised.related(to: prior.pages[0]).isEmpty)
        #expect(cold.related(to: prior.pages[3]).isEmpty)
        #expect(revised.matching("erosion").map(\.number) == [1])
        try await store.setChapter(.automatic, at: pages[3].id)
        #expect(try await read().pages[3].chapterName == nil)
    }
}

@Test func localBodyCoverageDoesNotExpandChapterOrCloudExcerpts() async throws {
    let text = [
        "Delta alphabet bravo charlie echo foxtrot golf hotel india juliet kilo lima mike",
        "Sample evidence starts here", "unindexed sapphire", "late zircon",
    ]
    let outline = await indexed([text.joined(separator: "|")])
    let digest = try #require(outline.pages[0].digest)
    #expect(digest.evidence.count == 4 && digest.excerpt.count == 2)
    let hit = try #require(outline.search("zircon").first)
    let line = try #require(hit.line)
    #expect(hit.kind == .original && line.text == text.last)
    #expect(hit.page.location(of: line)?.region == line.fragment.region)
    let selection = try #require(DeepSeekSelection(outline, range: 1...1))
    #expect(selection.excerpts.first?.lines == Array(text.prefix(2)))
    let json = try JSONEncoder().encode(digest)
    #expect(try JSONDecoder().decode(PageDigest.self, from: json) == digest)
    let many = (0..<110).map { Fragment("Local evidence \($0)", at: line.fragment.region) }
    let long = try #require(await PageIndexer().digest(ink: many, printLayout: nil))
    #expect(long.evidence.count == 80)
}

@Test func partialQueriesReturnTheActualLineAndAmbiguousTitlesNeedSupport() async throws {
    let pages = await indexed(["Bass fishing|Quiet pond", "Bass player|Amplifier cable"])
    #expect(pages.related(to: pages.pages[0]).isEmpty)
    let outline = await indexed(["Expedition|The observatory overlooks a glacier.", "", "Lunar terrain"])
    let hit = try #require(outline.search("glacier record").first)
    #expect(hit.kind == .partial)
    #expect(hit.line?.text.contains("glacier") == true)
    #expect(outline.search("unrecorded").isEmpty)
    #expect(outline.matching("   ") == outline.pages)
}

@Test func relatedEvidenceUsesOriginalSpellingInBothPages() async throws {
    let outline = await indexed(["Évaporation|Une mare se vide.", "", "Evaporation|Slow changes."])
    let link = try #require(outline.related(to: outline.pages[0]).first)
    #expect(link.sourceEvidence.text == "Évaporation")
    #expect(link.evidence?.text == "Evaporation")
    #expect(link.terms == ["Évaporation / Evaporation"])
    #expect(outline.search("evaporation").prefix(2).allSatisfy { $0.kind == .original })
}
