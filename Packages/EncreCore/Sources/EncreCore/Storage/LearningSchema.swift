import Foundation

extension CanvasStore {
    func migrateLearning(in db: Connection) throws {
        // Keep foreign_keys ON. Rename the whole dependency chain, then copy parents before children.
        let tables = ["study_questions", "review_cards", "review_events"]
        try db.run("DROP INDEX review_events_by_date")
        for name in tables { try db.run("ALTER TABLE \(name) RENAME TO legacy_\(name)") }
        try createReviewTables(in: db, sampleOnly: false)
        for name in tables {
            try db.run("INSERT INTO \(name) SELECT * FROM legacy_\(name) ORDER BY rowid")
        }
        for name in tables.reversed() { try db.run("DROP TABLE legacy_\(name)") }
        try db.run("ALTER TABLE study_questions ADD COLUMN evidence BLOB")
        try db.run("ALTER TABLE study_questions ADD COLUMN method TEXT NOT NULL DEFAULT 'sample'")
        try db.run("ALTER TABLE study_questions ADD COLUMN edits INTEGER NOT NULL DEFAULT 0")
        try db.run(
            """
            CREATE TABLE question_links(
                question INTEGER PRIMARY KEY REFERENCES study_questions(id) ON DELETE CASCADE,
                page INTEGER NOT NULL REFERENCES pages(id), revision INTEGER NOT NULL,
                signature BLOB NOT NULL, content TEXT NOT NULL, region BLOB NOT NULL
            )
            """)
        try db.run("CREATE INDEX links_by_page ON question_links(page)")
        try db.run(
            """
            CREATE TABLE pdf_books(
                notebook INTEGER PRIMARY KEY REFERENCES notebooks(id), original BLOB NOT NULL CHECK(length(original)>0)
            )
            """)
        try db.run(
            """
            CREATE TABLE pdf_pages(
                page INTEGER PRIMARY KEY REFERENCES pages(id), position INTEGER NOT NULL CHECK(position>=0),
                layout BLOB, parser INTEGER
            )
            """)
        try db.run("CREATE TABLE learning_pages(page INTEGER PRIMARY KEY REFERENCES pages(id))")
        try db.run(
            """
            CREATE VIEW active_learning AS SELECT a.* FROM active_handwriting a
            JOIN learning_pages l ON a.page = l.page
            """)
        try createTextQueue("learning_jobs", in: db)
        try db.run("CREATE INDEX learning_by_state ON learning_jobs(state, ready)")
        try db.run(
            """
            CREATE VIEW study_pages AS
            SELECT p.id AS page, p.revision, p.notebook, n.title, n.opened,
                   (SELECT count(*) FROM pages b WHERE b.notebook=n.id AND b.id<=p.id) AS page_number
            FROM pages p JOIN notebooks n ON p.notebook=n.id WHERE n.archived=0
            """)
        guard try db.query("PRAGMA foreign_key_check", map: { _ in true }).isEmpty else {
            throw StorageError("升级时发现失效的来源，已回滚")
        }
        try db.run("PRAGMA user_version = 4")
    }

    func enroll(_ page: Int64, in db: Connection) throws {
        try db.run(
            """
            INSERT OR IGNORE INTO learning_pages(page)
            SELECT id FROM pages WHERE id=? AND revision>0 AND NOT EXISTS(SELECT 1 FROM sample_pages WHERE page=id)
            """, [.integer(page)])
    }

    public func enableStudy(pageID: Int64) throws {
        try enroll(pageID, in: database())
    }

    public func importPDF(title: String, original: Data, pageCount: Int) throws -> Int64 {
        guard pageCount > 0, !original.isEmpty else { throw StorageError("PDF 没有可用的页面") }
        return try database().transaction { db in
            let book = try insertNotebook(title: title, paper: .plain, in: db)
            try db.run("INSERT INTO pdf_books VALUES(?,?)", [.integer(book), .blob(original)])
            try db.run(
                "INSERT INTO pdf_pages(page, position) SELECT id, 0 FROM pages WHERE notebook=?",
                [.integer(book)])
            for index in 1..<pageCount {
                try db.run("INSERT INTO pages(notebook,paper) VALUES(?,'plain')", [.integer(book)])
                try db.run(
                    "INSERT INTO pdf_pages(page,position) VALUES(?,?)",
                    [.integer(db.insertedID), .integer(Int64(index))])
            }
            return book
        }
    }

    public func pdfOriginal(page: Int64) throws -> Data {
        guard
            let data = try database().query(
                """
                SELECT CASE WHEN f.attachment IS NULL THEN b.original ELSE d.original END
                FROM pdf_pages f JOIN pages p ON p.id=f.page
                LEFT JOIN pdf_books b ON b.notebook=p.notebook
                LEFT JOIN attachments d ON d.id=f.attachment WHERE f.page=?
                """, [.integer(page)], map: { SQLRow($0).data(0) }
            ).first, !data.isEmpty
        else {
            throw StorageError("缺少教材原件")
        }
        return data
    }

    func layout(page: Int64, parser: Int64) throws -> PrintLayout? {
        let data = try database().query(
            "SELECT layout FROM pdf_pages WHERE page=? AND parser=?",
            [.integer(page), .integer(parser)]
        ) { SQLRow($0).data(0) }.first
        return data.flatMap { try? JSONDecoder().decode(PrintLayout.self, from: $0) }
    }

    func cache(_ layout: PrintLayout, page: Int64, parser: Int64) throws {
        // The source is immutable. A new ink revision can still reuse this exact layout.
        try database().run(
            "UPDATE pdf_pages SET layout=?,parser=? WHERE page=?",
            [.blob(try JSONEncoder().encode(layout)), .integer(parser), .integer(page)], requireChange: true)
    }
}
