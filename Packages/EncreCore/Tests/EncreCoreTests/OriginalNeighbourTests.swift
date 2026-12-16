import Foundation
import Testing
@testable import EncreCore

@Test func uncertainIndexMayConsultOriginalNeighboursWithoutJoiningChapters() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "Book", original: Data([2]), pageCount: 5)
        let job = try #require(try await store.pendingDocument(in: book))
        let ids = job.ticket.pages
        let first = try #require(try await store.documentGuide(book: book, page: ids[2]))
        #expect(first.before == nil && first.after == nil)
        #expect(try await store.beginDocument(job, marks: [], connection: nil))
        let check = CanvasStore(databaseURL: url)
        let fallback = try #require(try await check.documentGuide(book: book, page: ids[2]))
        #expect(fallback.previous == nil && fallback.next == nil)
        #expect(fallback.before == ids[1] && fallback.after == ids[3])
        #expect(try fallback.signature() != first.signature())
        var doc = DocumentIndex(count: 5, chapters: (2...4).map {
            .init(start: $0, end: $0, title: "Class \($0)", evidence: .reviewed, sections: [])
        })
        try await store.saveDocument(doc, for: job.ticket)
        let anchored = try #require(try await check.documentGuide(book: book, page: ids[2]))
        #expect(anchored.before == nil && anchored.after == nil)
        let ticket = try #require(try await store.documentTicket(in: book))
        doc.fromExcerpts = true
        try await store.saveDocument(doc, for: ticket)
        let intro = try #require(try await check.documentGuide(book: book, page: ids[0]))
        #expect(intro.before == nil && intro.after == nil)
        let inside = try #require(try await check.documentGuide(book: book, page: ids[1]))
        #expect(inside.before == nil && inside.after == ids[2] && inside.next == nil)
        let last = try #require(try await check.documentGuide(book: book, page: ids[3]))
        #expect(last.before == ids[2] && last.after == nil)
        try await store.setChapter(.start, at: ids[2], title: "Private")
        #expect(try await check.documentGuide(book: book, page: ids[1])?.after == nil)
        let own = try #require(try await check.documentGuide(book: book, page: ids[2]))
        #expect(own.before == nil && own.after == nil && own.title == "Private")
    }
}

@Test func possibleReferencesDoNotJumpOverInsertedOrMovedPages() async throws {
    try await withStudyStore { store, _ in
        let book = try await store.importPDF(title: "Book", original: Data([2]), pageCount: 5)
        let job = try #require(try await store.pendingDocument(in: book))
        let ids = job.ticket.pages
        #expect(try await store.beginDocument(job, marks: [], connection: nil))
        _ = try await store.insertPDF(Data([1]), pages: 10..<11, in: book, at: 2)
        let blocked = try #require(try await store.documentGuide(book: book, page: ids[2]))
        #expect(blocked.before == nil && blocked.after == ids[3])
        try await store.movePage(ids[3], in: book, to: 0)
        let moved = try #require(try await store.documentGuide(book: book, page: ids[2]))
        #expect(moved.before == nil && moved.after == nil)
        #expect(moved.physical == 3)
    }
}
