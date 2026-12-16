import Foundation
import Testing
@testable import EncreCore

@Test func absentLocalReaderCanResumeWithoutEverGainingCloudAccess() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "old", original: Data([1,2]), pageCount: 3)
        let job = try #require(try await store.pendingDocument(in: book))
        let marks = [DocumentIndex.Entry(page: 1, title: "Course")]
        #expect(try await store.beginDocument(job, marks: marks, connection: nil, waitingForDevice: true))
        let grant = UUID()
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.pendingDocument(in: book, importedWith: grant, pictures: true) == nil)
        #expect(try await reopened.documentGuide(book: book, page: job.ticket.pages[1])?.bookmark == "Course")
        let resumed = try #require(try await reopened.pendingDocument(
            in: book, importedWith: grant, pictures: true, deviceAvailable: true))
        #expect(resumed.authorization == nil && !resumed.pictures)
        #expect(try await !reopened.beginDocument(resumed, marks: marks, connection: grant))
        // If this local read is interrupted, the next operation can resume it for free.
        let next = try #require(try await store.pendingDocument(in: book, deviceAvailable: true))
        #expect(try await store.beginDocument(next, marks: marks, connection: nil))
        #expect(try await !reopened.beginDocument(resumed, marks: marks, connection: nil))
        let doc = DocumentIndex(count: 3, chapters: [
            .init(start: 1, end: 3, title: "Optics", evidence: .reviewed, sections: [])
        ])
        try await store.saveDocument(doc, for: next.ticket)
        #expect(try await reopened.pendingDocument(in: book, deviceAvailable: true) == nil)
        let guide = try #require(try await reopened.documentGuide(book: book, page: next.ticket.pages[1]))
        #expect(guide.title == "Optics")
        #expect(guide.previous == next.ticket.pages.first && guide.next == next.ticket.pages.last)
    }
}

@Test func waitingForDeviceNeverRepeatsPaidTrafficOrRestoresImageGrant() async throws {
    try await withStudyStore { store, url in
        let key = UUID()
        let read = try await store.importPDF(title: "paid", original: Data([0]), pageCount: 1)
        let charged = try #require(try await store.pendingDocument(in: read, importedWith: key, pictures: true))
        #expect(try await !store.beginDocument(charged, marks: [], connection: key, waitingForDevice: true))
        #expect(try await store.beginDocument(charged, marks: [], connection: key))
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.pendingDocument(in: read, importedWith: key, pictures: true, deviceAvailable: true) == nil)
        let other = try await store.importPDF(title: "other", original: Data([0]), pageCount: 1)
        let skipped = try #require(try await store.pendingDocument(in: other, importedWith: key, pictures: true))
        #expect(try await store.beginDocument(skipped, marks: [], connection: nil, waitingForDevice: true))
        #expect(try await !reopened.beginDocument(skipped, marks: [], connection: key))
        let pending = try #require(try await reopened.pendingDocument(in: other, deviceAvailable: true))
        #expect(pending.authorization == nil && !pending.pictures)
        try await store.setArchived(true, notebook: other)
        #expect(try await reopened.pendingDocument(in: other, deviceAvailable: true) == nil)
        #expect(try await !reopened.beginDocument(pending, marks: [], connection: nil))
    }
}
