import Foundation
import Testing

@testable import EncreCore

private let pdfQueue = AnalysisQueue.learning("pdf-recovery")

private func claimPDF(_ store: CanvasStore, at date: Date) async throws -> AnalysisJob {
    guard case .run(let job) = try await store.nextAnalysis(at: date, settle: 0, queue: pdfQueue)
    else { throw TestError.noJob }
    return job
}

private func scannedWord() throws -> StudyInput {
    let area = try #require(PageRegion(x: 0.23, y: 0.31, width: 0.11, height: 0.03))
    let focus = Fragment("acacia", at: area)
    let sentence = Fragment("L’arbre est un acacia.", at: area)
    return StudyInput(
        key: "pdf/sample",
        evidence: Evidence(origin: .ocr, focus: focus, line: [sentence], context: "", note: nil))
}

@Test func interruptedPDFLearningCannotPublishALateQuestionOrCacheALateDecline() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "Scan", original: Data([1, 3]), pageCount: 2)
        let page = try await store.pages(in: book)[1].id
        try await store.save(Data([1]), for: page, expecting: 0)
        let first = try await claimPDF(store, at: baseline)
        let guide = try #require(try await store.documentGuide(book: book, page: page))
        let input = try scannedWord()
        let draft = input.draft(nil)
        let decline = [input.key: try input.evidenceDigest()]
        let expires = baseline.addingTimeInterval(CanvasStore.leaseDuration)

        let restored = CanvasStore(databaseURL: url)
        #expect(try await !store.finishLearning(first, unchanged: [], drafts: [draft], document: guide, at: expires))
        let retry = try await claimPDF(restored, at: expires)
        #expect(first.pdfIndex == 1 && retry.pdfIndex == first.pdfIndex && retry.pageID == page)
        #expect(retry.attempt == 2 && retry.lease != first.lease && retry.revision == first.revision)
        #expect(try await restored.finishLearning(retry, unchanged: [], drafts: [draft], document: guide, at: expires))
        #expect(try await !store.finishLearning(first, unchanged: [], drafts: [], document: guide, declined: decline, at: expires))

        let again = CanvasStore(databaseURL: url)
        let state = try await again.studyOverview()
        #expect(state.suggestions.map(\.answer) == ["acacia"])
        #expect(state.suggestions.first?.source.pageID == page)
        #expect(state.cards.isEmpty)
        let use = try await again.documentUse(guide, on: page)
        #expect(use.unchanged && use.declined.isEmpty)
        if case .idle = try await again.nextAnalysis(at: expires, settle: 0, queue: pdfQueue) {
        } else {
            Issue.record("A completed PDF revision was scheduled again")
        }
    }
}

@Test func erasingWhileARecoveredPDFJobRunsRetiresBothOwners() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "Scan", original: Data([4, 7]), pageCount: 2)
        let page = try await store.pages(in: book)[1].id
        try await store.save(Data([1]), for: page, expecting: 0)
        let first = try await claimPDF(store, at: baseline)
        let expires = baseline.addingTimeInterval(CanvasStore.leaseDuration)
        let restored = CanvasStore(databaseURL: url)
        let retry = try await claimPDF(restored, at: expires)
        let guide = try #require(try await restored.documentGuide(book: book, page: page))
        try await store.save(Data([2]), for: page, expecting: 1)
        let erased = try await claimPDF(store, at: expires)
        #expect(erased.revision == 2 && erased.attempt == 1)
        #expect(try await store.finishLearning(erased, unchanged: [], drafts: [], document: guide, at: expires))

        let draft = try scannedWord().draft(nil)
        for late in [first, retry] {
            #expect(try await !restored.finishLearning(late, unchanged: [], drafts: [draft], document: guide, at: expires))
            #expect(try await !restored.fail(late, message: "late", at: expires))
        }
        let state = try await CanvasStore(databaseURL: url).studyOverview()
        #expect(state.suggestions.isEmpty && state.cards.isEmpty)
        #expect(state.analyses.contains { $0.pageID == page && $0.state == .completed && $0.revision == 2 })
    }
}
