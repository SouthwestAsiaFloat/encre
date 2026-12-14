import Foundation

extension CanvasStore {
    // Runs inside the same migration transaction as the 0.1 → 0.2 conversion when applicable.
    func migrateStudy(in db: Connection) throws {
        try db.run(
            """
            CREATE TABLE sample_pages (
                page INTEGER PRIMARY KEY REFERENCES pages(id),
                original BLOB NOT NULL CHECK(length(original) > 0)
            )
            """)
        try db.run(
            """
            CREATE VIEW active_samples AS
            SELECT p.id AS page, p.revision, p.notebook, n.title, n.opened,
                (SELECT count(*) FROM pages sibling
                 WHERE sibling.notebook = n.id AND sibling.id <= p.id) AS page_number
            FROM sample_pages s JOIN pages p ON s.page = p.id JOIN notebooks n ON n.id = p.notebook
            WHERE n.archived = 0
            """)
        try db.run(
            """
            CREATE TABLE analysis_jobs (
                page INTEGER PRIMARY KEY REFERENCES sample_pages(page),
                revision INTEGER NOT NULL, rule INTEGER NOT NULL,
                state TEXT NOT NULL CHECK (state IN ('pending','running','completed','failed')),
                attempts INTEGER NOT NULL DEFAULT 0, ready REAL NOT NULL,
                lease TEXT, lease_until REAL, message TEXT, matches INTEGER NOT NULL DEFAULT 0,
                CHECK ((state = 'running') = (lease IS NOT NULL AND lease_until IS NOT NULL))
            )
            """)
        try createReviewTables(in: db, sampleOnly: true)
        try db.run("PRAGMA user_version = 2")
    }

    func createReviewTables(in db: Connection, sampleOnly: Bool) throws {
        let parent = sampleOnly ? "sample_pages(page)" : "pages(id)"
        try db.run(
            """
            CREATE TABLE study_questions (
                id INTEGER PRIMARY KEY, page INTEGER NOT NULL REFERENCES \(parent),
                item_key TEXT NOT NULL, revision INTEGER NOT NULL, rule INTEGER NOT NULL,
                x REAL NOT NULL, y REAL NOT NULL, width REAL NOT NULL, height REAL NOT NULL,
                excerpt TEXT NOT NULL, question TEXT NOT NULL, answer TEXT NOT NULL,
                decision TEXT NOT NULL DEFAULT 'proposed' CHECK (decision IN ('proposed','accepted','dismissed')),
                UNIQUE(page, item_key)
            )
            """)
        try db.run(
            """
            CREATE TABLE review_cards (
                question INTEGER PRIMARY KEY REFERENCES study_questions(id),
                due REAL NOT NULL, reviews INTEGER NOT NULL DEFAULT 0,
                confirmed_revision INTEGER, archived INTEGER NOT NULL DEFAULT 0
            )
            """)
        try db.run(
            """
            CREATE TABLE review_events (
                id TEXT PRIMARY KEY NOT NULL, card INTEGER NOT NULL REFERENCES review_cards(question),
                ordinal INTEGER NOT NULL, grade TEXT NOT NULL CHECK (grade IN ('again','hard','good','easy')),
                reviewed REAL NOT NULL, due REAL NOT NULL, UNIQUE(card, ordinal)
            )
            """)
        try db.run("CREATE INDEX review_events_by_date ON review_events(reviewed DESC)")
    }

    /// Explicitly registering a fresh page keeps all personal notebooks out of the sample pipeline.
    public func createSampleNotebook(drawing: Data) throws -> Int64 {
        guard !drawing.isEmpty else { throw StorageError("无法建立空白样本") }
        return try database().transaction { db in
            let book = try insertNotebook(title: "四季 · 手写示例", paper: .dots, in: db)
            try db.run(
                "UPDATE pages SET drawing = ?, revision = 1 WHERE notebook = ?",
                [.blob(drawing), .integer(book)], requireChange: true)
            try db.run(
                "INSERT INTO sample_pages(page, original) SELECT id, drawing FROM pages WHERE notebook = ?",
                [.integer(book)], requireChange: true)
            return book
        }
    }
}
