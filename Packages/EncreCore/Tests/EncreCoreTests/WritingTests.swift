import Foundation
import Testing

@testable import EncreCore

@Test func mixedDocumentsAndPerPageStylesSurviveReopen() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "Cours", original: Data([1]), pageCount: 2)
        let old = try await store.pages(in: book)
        let sheet = try await store.insertPaper(PaperStyle(.grid), in: book, at: 1)
        let drawing = Data([9, 8, 7])
        try await store.save(drawing, for: sheet, expecting: 0)
        let style = PaperStyle(.cornell, rgb: 0xfffaed, spacing: .tight)
        try await store.setStyle(style, for: sheet, makeDefault: true)
        try await store.setBookmark(true, page: sheet)
        let pdf = try await store.insertPDF(Data([2]), pages: 0..<2, in: book, at: 1)
        let photo = try await store.insertPDF(Data([3]), pages: 0..<1, in: book, at: 0, photo: true)
        let reopened = CanvasStore(databaseURL: url)
        let list = try await reopened.pages(in: book)
        #expect(list.map(\.pdfIndex) == [0, 0, 0, 1, nil, 1])
        #expect(list[0].isPhoto && list[0].id == photo)
        #expect(list[1] == old[0] && list.last == old.last)
        #expect(list[2].id == pdf && list[2].attachmentID == list[3].attachmentID)
        #expect(try await reopened.pdfOriginal(page: old[0].id) == Data([1]))
        #expect(try await reopened.pdfOriginal(page: list[3].id) == Data([2]))
        #expect(try await reopened.pdfOriginal(page: photo) == Data([3]))
        #expect(list[4].style == style && list[4].bookmarked)
        #expect(try await reopened.defaultStyle(in: book) == style)
        let stored = try await reopened.drawing(for: sheet)
        #expect(stored.revision == 1 && stored.data == drawing)
        await #expect(throws: StorageError.self) {
            try await reopened.setPaper(.grid, for: pdf)
        }
        await #expect(throws: StorageError.self) {
            try await reopened.setStyle(style, for: photo, makeDefault: false)
        }
        await #expect(throws: StorageError.self) {
            try await reopened.insertPDF(Data([4]), pages: 0..<2, in: book, at: 100)
        }
        #expect(try await reopened.pages(in: book) == list)
    }
}

@Test func reorderChangesFolioWithoutResettingReview() async throws {
    try await withStudyStore { store, url in
        let question = try #require(try await completeSample(store).first)
        try await store.decide(question, as: .accepted, at: baseline)
        let card = try #require(try await store.studyOverview().cards.first)
        let due = try await store.rate(card, grade: .good, eventID: UUID(), at: baseline)
        let book = question.source.notebookID
        let inserted = try await store.insertPaper(PaperStyle(.handwriting), in: book, at: 0)
        let last = try await store.appendPage(to: book, paper: .plain)
        try await store.movePage(last, in: book, to: 1)
        let reopened = CanvasStore(databaseURL: url)
        let pages = try await reopened.pages(in: book)
        #expect(pages.map(\.id) == [inserted, last, question.source.pageID])
        let saved = try #require(try await reopened.studyOverview().cards.first)
        #expect(saved.item.source.pageNumber == 3 && saved.item.source.pageID == question.source.pageID)
        #expect(saved.id == card.id && saved.due == due && saved.reviewCount == 1)
        try await reopened.movePage(inserted, in: book, to: 2)
        #expect(try await reopened.studyOverview().cards.first?.item.source.pageNumber == 2)
    }
}

@Test func upgradeFrom065PreservesDocumentOrderInkAndIndexPermission() async throws {
    try await withStudyStore { store, url in
        let book = try await store.importPDF(title: "Source", original: Data([4, 2]), pageCount: 2)
        let pages = try await store.pages(in: book)
        let last = pages[1].id
        try await store.save(Data([7, 8]), for: last, expecting: 0)
        try await store.remember(page: last, in: book)
        let db = try Connection(url: url)
        // Roll back only the schema changes introduced by version 14.
        try db.run("DROP TRIGGER number_new_pages")
        try db.run("DROP TABLE paper_defaults")
        try db.run("DROP INDEX page_order")
        for view in ["study_pages", "active_samples"] {
            let sql = try #require(
                try db.query("SELECT sql FROM sqlite_master WHERE name=?", [.text(view)]) {
                    SQLRow($0).text(0)
                }.first)
            try db.run("DROP VIEW \(view)")
            try db.run(
                sql.replacingOccurrences(
                    of: "p.folio", with: "(SELECT count(*) FROM pages b WHERE b.notebook=n.id AND b.id<=p.id)"))
        }
        for column in ["folio", "tint", "bookmark", "spacing"] {
            try db.run("ALTER TABLE pages DROP COLUMN \(column)")
        }
        try db.run("ALTER TABLE pdf_pages DROP COLUMN attachment")
        try db.run("DROP TABLE attachments")
        try db.run("DROP TABLE outline_books")
        try db.run(
            "CREATE TABLE outline_books(notebook INTEGER PRIMARY KEY REFERENCES pdf_books(notebook) ON DELETE CASCADE)"
        )
        try db.run("INSERT INTO outline_books VALUES(?)", [.integer(book)])
        try db.run("PRAGMA user_version=13")

        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.pages(in: book) == pages)
        #expect(try await reopened.notebooks().first?.lastPageID == last)
        #expect(try await reopened.pdfOriginal(page: last) == Data([4, 2]))
        let drawing = try await reopened.drawing(for: last)
        #expect(drawing.data == Data([7, 8]) && drawing.revision == 1)
        #expect(try db.query("SELECT notebook FROM outline_books") { SQLRow($0).integer(0) } == [book])
        #expect(try db.query("PRAGMA foreign_key_check") { _ in true }.isEmpty)
    }
}
