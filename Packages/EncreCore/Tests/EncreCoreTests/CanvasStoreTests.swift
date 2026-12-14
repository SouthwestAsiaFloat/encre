import EncreCore
import Foundation
import SQLite3
import Testing

private func temporaryStore(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory.appending(path: "canvas.sqlite3"))
}

private func seed(_ url: URL, sql: String) throws {
    var handle: OpaquePointer?
    try #require(sqlite3_open(url.path, &handle) == SQLITE_OK)
    defer { sqlite3_close(handle) }
    try #require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
}

@Test func reopenAndEditSinglePage() async throws {
    try await temporaryStore { url in
        let original = Data([0x00, 0x80, 0xff, 0x00])
        let store = CanvasStore(databaseURL: url)
        let page = try #require(try await store.notebooks().first?.lastPageID)
        #expect(try await store.drawing(for: page).data == nil)
        try await store.save(original, for: page, expecting: 0)
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.drawing(for: page).data == original)
        let edited = Data(original.prefix(2))
        try await reopened.save(edited, for: page, expecting: 1)
        #expect(try await CanvasStore(databaseURL: url).drawing(for: page).data == edited)
    }
}

@Test func migratesLegacyDrawingOnlyOnce() async throws {
    try await temporaryStore { url in
        try seed(
            url,
            sql: """
                CREATE TABLE canvas_page(id INTEGER PRIMARY KEY CHECK(id=1), drawing BLOB NOT NULL);
                INSERT INTO canvas_page VALUES(1, x'0080FF00');
                """)
        let store = CanvasStore(databaseURL: url)
        let book = try #require(try await store.notebooks().first)
        let page = try #require(try await store.pages(in: book.id).first)
        #expect(page.paper == .plain)
        #expect(try await store.drawing(for: page.id).data == Data([0, 128, 255, 0]))
        try await store.save(Data([42]), for: page.id, expecting: 1)
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.notebooks().count == 1)
        #expect(try await reopened.drawing(for: page.id).data == Data([42]))
    }
}

@Test func pagesAndNotebooksStayIsolated() async throws {
    try await temporaryStore { url in
        let store = CanvasStore(databaseURL: url)
        let a = try #require(try await store.notebooks().first)
        let first = try #require(a.lastPageID)
        let second = try await store.appendPage(to: a.id, paper: .ruled)
        let b = try await store.createNotebook(title: "  L'été  ", paper: .dots)
        let third = try #require(try await store.pages(in: b).first?.id)
        try await store.save(Data([1]), for: first, expecting: 0)
        try await store.save(Data([3]), for: third, expecting: 0)
        try await store.save(Data([2]), for: second, expecting: 0)
        try await store.setPaper(.grid, for: second)
        try await store.remember(page: second, in: a.id)
        await #expect(throws: (any Error).self) { try await store.remember(page: third, in: a.id) }
        await #expect(throws: (any Error).self) { try await store.save(Data([0]), for: -1, expecting: 0) }
        await #expect(throws: (any Error).self) { try await store.appendPage(to: -1, paper: .dots) }
        let reopened = CanvasStore(databaseURL: url)
        let books = try await reopened.notebooks()
        #expect(books.map(\.id) == [a.id, b])
        #expect(books.map(\.pageCount) == [2, 1])
        #expect(books.first?.lastPageID == second)
        #expect(books.last?.title == "L'été")
        #expect(try await reopened.pages(in: a.id).map(\.paper) == [.dots, .grid])
        for (i, id) in [first, second, third].enumerated() {
            #expect(try await reopened.drawing(for: id).data == Data([UInt8(i + 1)]))
        }
    }
}

@Test func archiveAndRestore() async throws {
    try await temporaryStore { url in
        let store = CanvasStore(databaseURL: url)
        let book = try #require(try await store.notebooks().first)
        try await store.rename(book.id, to: "中文 · Français")
        await #expect(throws: (any Error).self) { try await store.rename(book.id, to: "   ") }
        try await store.setArchived(true, notebook: book.id)
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.notebooks().first?.archived == true)
        try await reopened.setArchived(false, notebook: book.id)
        #expect(try await store.notebooks().first?.title == "中文 · Français")
        #expect(try await store.notebooks().first?.archived == false)
    }
}

@Test func unreadableDatabaseIsPreserved() async throws {
    try await temporaryStore { url in
        let damaged = Data(repeating: 0x7f, count: 512)
        try damaged.write(to: url)
        let store = CanvasStore(databaseURL: url)
        await #expect(throws: (any Error).self) { try await store.notebooks() }
        #expect(try Data(contentsOf: url) == damaged)
    }
}

@Test func futureVersionIsPreserved() async throws {
    try await temporaryStore { url in
        try seed(url, sql: "PRAGMA user_version=27")
        let before = try Data(contentsOf: url)
        let store = CanvasStore(databaseURL: url)
        await #expect(throws: (any Error).self) { try await store.notebooks() }
        #expect(try Data(contentsOf: url) == before)
    }
}

@Test func staleRevisionCannotOverwriteLaterInk() async throws {
    try await temporaryStore { url in
        let store = CanvasStore(databaseURL: url)
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let original = try await store.drawing(for: page)
        let revision = try await store.save(Data([1]), for: page, expecting: original.revision)
        try await store.setPaper(.grid, for: page)
        #expect(try await store.drawing(for: page).revision == revision)
        try await store.save(Data([2]), for: page, expecting: revision)
        await #expect(throws: (any Error).self) { try await store.save(Data([3]), for: page, expecting: revision) }
        let latest = try await CanvasStore(databaseURL: url).drawing(for: page)
        #expect(latest.data == Data([2]))
        #expect(latest.revision == 2)
    }
}

@Test func failedMigrationRollsBackAndCanRetry() async throws {
    try await temporaryStore { url in
        try seed(
            url,
            sql: """
                CREATE TABLE canvas_page(id INTEGER PRIMARY KEY, old_drawing BLOB NOT NULL);
                INSERT INTO canvas_page VALUES (1, x'CAFE');
                """)
        let store = CanvasStore(databaseURL: url)
        await #expect(throws: (any Error).self) { try await store.notebooks() }
        try seed(url, sql: "ALTER TABLE canvas_page RENAME COLUMN old_drawing TO drawing")
        let page = try #require(try await store.notebooks().first?.lastPageID)
        let stored = try await store.drawing(for: page)
        #expect(stored.revision == 1)
        #expect(stored.data == Data([0xca, 0xfe]))
    }
}

@Test func upgradeFrom02PreservesExistingPagesWithoutOptingThemIn() async throws {
    try await temporaryStore { url in
        try seed(
            url,
            sql: """
                CREATE TABLE notebooks (
                    id INTEGER PRIMARY KEY, title TEXT NOT NULL, modified REAL NOT NULL, opened INTEGER NOT NULL,
                    archived INTEGER NOT NULL DEFAULT 0, last_page INTEGER
                );
                CREATE TABLE pages (
                    id INTEGER PRIMARY KEY, notebook INTEGER NOT NULL REFERENCES notebooks(id),
                    paper TEXT NOT NULL, drawing BLOB, revision INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX pages_by_notebook ON pages(notebook);
                INSERT INTO notebooks VALUES(5, 'A', 1200, 9, 0, 9), (8, 'B', 1300, 8, 1, 11);
                INSERT INTO pages VALUES(7, 5, 'dots', NULL, 0), (9, 5, 'ruled', x'00FF80', 19),
                                        (11, 8, 'grid', x'CAFE', 6);
                PRAGMA user_version = 1;
                """)
        let store = CanvasStore(databaseURL: url)
        let books = try await store.notebooks()
        #expect(books.map(\.id) == [5, 8])
        #expect(books.map(\.archived) == [false, true])
        #expect(books.map(\.lastPageID) == [9, 11])
        #expect(try await store.pages(in: 5).map(\.isSample) == [false, false])
        #expect(try await store.pages(in: 8).first?.paper == .grid)
        let existing = try await store.drawing(for: 9)
        #expect(existing.revision == 19)
        #expect(existing.data == Data([0x00, 0xff, 0x80]))
        #expect(try await store.studyOverview().analyses.isEmpty)
        try await store.save(Data([3]), for: 9, expecting: 19)
        let reopen = CanvasStore(databaseURL: url)
        #expect(try await reopen.drawing(for: 9).revision == 20)
        #expect(try await reopen.drawing(for: 11).data == Data([0xca, 0xfe]))
        #expect(try await reopen.studyOverview().analyses.isEmpty)
    }
}
