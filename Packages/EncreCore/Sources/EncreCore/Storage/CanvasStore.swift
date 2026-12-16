import Foundation
import SQLite3

/// Each page stores the original drawing bytes. The app owns the drawing format.
public actor CanvasStore {
    private let databaseURL: URL
    private var connection: Connection?
    nonisolated let outlineProjector = OutlineProjector()

    public init(databaseURL: URL) { self.databaseURL = databaseURL }

    public func notebooks() throws -> [Notebook] {
        try database().query(
            """
            SELECT n.id, n.title, COUNT(p.id), n.last_page, n.modified, n.archived
            FROM notebooks n LEFT JOIN pages p ON p.notebook = n.id
            GROUP BY n.id ORDER BY n.opened DESC, n.id DESC
            """
        ) { row in
            Notebook(
                id: sqlite3_column_int64(row, 0),
                title: String(cString: sqlite3_column_text(row, 1)),
                pageCount: Int(sqlite3_column_int64(row, 2)),
                lastPageID: sqlite3_column_type(row, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(row, 3),
                modified: Date(timeIntervalSince1970: sqlite3_column_double(row, 4)),
                archived: sqlite3_column_int(row, 5) != 0)
        }
    }

    public func pages(in notebook: Int64) throws -> [Page] {
        try database().query(
            """
            SELECT p.id, paper, EXISTS(SELECT 1 FROM sample_pages s WHERE s.page = p.id),
                   f.position, p.tint, p.spacing, p.bookmark, f.attachment, d.photo
            FROM pages p LEFT JOIN pdf_pages f ON f.page=p.id
            LEFT JOIN attachments d ON d.id=f.attachment WHERE p.notebook = ? ORDER BY p.folio
            """, [.integer(notebook)]
        ) {
            row in
            guard let paper = Paper(rawValue: String(cString: sqlite3_column_text(row, 1))) else {
                throw StorageError("无法识别纸张类型")
            }
            return Page(
                id: sqlite3_column_int64(row, 0),
                style: PaperStyle(paper, rgb: UInt32(truncatingIfNeeded: SQLRow(row).integer(4)),
                                  spacing: PaperStyle.Spacing(rawValue: SQLRow(row).text(5)) ?? .standard),
                bookmarked: SQLRow(row).integer(6) != 0,
                attachmentID: SQLRow(row).isNull(7) ? nil : SQLRow(row).integer(7),
                isPhoto: SQLRow(row).integer(8) != 0,
                isSample: sqlite3_column_int(row, 2) != 0,
                pdfIndex: SQLRow(row).isNull(3) ? nil : Int(SQLRow(row).integer(3)))
        }
    }

    public func drawing(for page: Int64) throws -> StoredDrawing {
        let rows = try database().query("SELECT revision, drawing FROM pages WHERE id = ?", [.integer(page)])
        {
            row in
            let revision = sqlite3_column_int64(row, 0)
            if sqlite3_column_type(row, 1) == SQLITE_NULL {
                return StoredDrawing(revision: revision, data: nil)
            }
            guard let bytes = sqlite3_column_blob(row, 1) else { throw StorageError("笔迹数据不完整") }
            return StoredDrawing(
                revision: revision, data: Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1))))
        }
        guard let drawing = rows.first else { throw StorageError("页面不存在") }
        return drawing
    }

    @discardableResult
    public func save(_ data: Data, for page: Int64, expecting revision: Int64) throws -> Int64 {
        guard !data.isEmpty else { throw StorageError("不能写入空的笔迹数据") }
        let db = try database()
        try db.transaction { db in
            try db.run(
                "UPDATE pages SET drawing = ?, revision = revision + 1 WHERE id = ? AND revision = ?",
                [.blob(data), .integer(page), .integer(revision)])
            guard db.changed else { throw StorageError("页面已变更，已阻止覆盖") }
            try touch(page, in: db)
            try db.run("DELETE FROM study_readings WHERE page=?", [.integer(page)])
            try invalidateChapters(for: page, in: db)
            try invalidateRun(page: page, in: db)
            try enroll(page, in: db)
        }
        return revision + 1
    }

    public func createNotebook(title: String, paper: Paper) throws -> Int64 {
        let db = try database()
        return try db.transaction { db in
            try insertNotebook(title: title, paper: paper, in: db)
        }
    }

    public func rename(_ notebook: Int64, to title: String) throws {
        try database().run(
            "UPDATE notebooks SET title = ?, modified = ? WHERE id = ?",
            [.text(try validated(title)), .date(.now), .integer(notebook)], requireChange: true)
    }

    public func setArchived(_ archived: Bool, notebook: Int64) throws {
        try database().transaction { db in
            try db.run(
                "UPDATE notebooks SET archived = ? WHERE id = ?",
                [.integer(archived ? 1 : 0), .integer(notebook)], requireChange: true)
            if archived {
                try db.run("DELETE FROM study_runs WHERE notebook=?", [.integer(notebook)])
                for table in ["analysis_jobs", "handwriting_jobs", "learning_jobs", "outline_jobs"] {
                    try db.run(
                        """
                        UPDATE \(table) SET state = 'pending', lease = NULL, lease_until = NULL, attempts = 0
                        WHERE state = 'running' AND page IN (SELECT id FROM pages WHERE notebook = ?)
                        """, [.integer(notebook)])
                }
            }
        }
    }

    public func appendPage(to notebook: Int64, paper: Paper) throws -> Int64 {
        let db = try database()
        return try db.transaction { db in
            try db.run(
                "INSERT INTO pages(notebook, paper) VALUES (?, ?)",
                [.integer(notebook), .text(paper.rawValue)])
            let page = db.insertedID
            try db.run(
                "UPDATE notebooks SET last_page = ?, modified = ? WHERE id = ?",
                [.integer(page), .date(.now), .integer(notebook)], requireChange: true)
            return page
        }
    }

    public func setPaper(_ paper: Paper, for page: Int64) throws {
        let db = try database()
        try db.transaction { db in
            try db.run(
                "UPDATE pages SET paper = ? WHERE id = ? AND NOT EXISTS(SELECT 1 FROM pdf_pages WHERE page=pages.id)",
                [.text(paper.rawValue), .integer(page)],
                requireChange: true)
            try touch(page, in: db)
        }
    }

    public func remember(page: Int64, in notebook: Int64) throws {
        try database().run(
            """
            UPDATE notebooks SET last_page = ?, opened = (SELECT MAX(opened) + 1 FROM notebooks)
            WHERE id = ? AND EXISTS(SELECT 1 FROM pages WHERE id = ? AND notebook = notebooks.id)
            """, [.integer(page), .integer(notebook), .integer(page)], requireChange: true)
    }

    private func validated(_ title: String) throws -> String {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !cleaned.utf8.contains(0) else { throw StorageError("请输入笔记本名称") }
        return cleaned
    }

    func touch(_ page: Int64, in db: Connection) throws {
        try db.run(
            "UPDATE notebooks SET modified = ? WHERE id = (SELECT notebook FROM pages WHERE id = ?)",
            [.date(.now), .integer(page)], requireChange: true)
    }

    func insertNotebook(title: String, paper: Paper, in db: Connection) throws -> Int64 {
        try db.run(
            """
            INSERT INTO notebooks(title, modified, opened)
            SELECT ?, ?, COALESCE(MAX(opened), 0) + 1 FROM notebooks
            """, [.text(try validated(title)), .date(.now)])
        let notebook = db.insertedID
        try db.run(
            "INSERT INTO pages(notebook, paper) VALUES (?, ?)", [.integer(notebook), .text(paper.rawValue)])
        try db.run(
            "UPDATE notebooks SET last_page = ? WHERE id = ?", [.integer(db.insertedID), .integer(notebook)])
        return notebook
    }

    func database() throws -> Connection {
        if let connection { return connection }
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try Connection(url: databaseURL)
        try db.run("PRAGMA foreign_keys = ON")
        try db.transaction { db in
            let version = try db.query("PRAGMA user_version") { sqlite3_column_int($0, 0) }.first
            switch version {
            case 0:
                try migrateSinglePage(in: db)
                fallthrough
            case 1:
                try migrateStudy(in: db)
                fallthrough
            case 2:
                try migrateHandwriting(in: db)
                fallthrough
            case 3:
                try migrateLearning(in: db)
                fallthrough
            case 4:
                try migrateOutline(in: db)
                fallthrough
            case 5:
                try migrateReviewPoints(in: db)
                fallthrough
            case 6:
                try db.run("ALTER TABLE learning_jobs ADD COLUMN lesson BLOB")
                try db.run("PRAGMA user_version=7")
                fallthrough
            case 7:
                try migrateChapters(in: db)
                fallthrough
            case 8:
                try migrateCoverage(in: db)
                fallthrough
            case 9:
                try migrateVisualSources(in: db)
                fallthrough
            case 10:
                let fields = try db.query("PRAGMA table_info(study_goals)") { SQLRow($0).text(1) }
                if !fields.contains("demand") { try db.run("ALTER TABLE study_goals ADD COLUMN demand BLOB") }
                try db.run("PRAGMA user_version=11")
                fallthrough
            case 11:
                try db.run("""
                    CREATE TABLE IF NOT EXISTS study_readings(
                      page INTEGER NOT NULL REFERENCES pages(id) ON DELETE CASCADE,
                      method TEXT NOT NULL, revision INTEGER NOT NULL, reading BLOB NOT NULL,
                      PRIMARY KEY(page,method))
                    """)
                try db.run("PRAGMA user_version=12")
                fallthrough
            case 12:
                try db.run("""
                    CREATE TABLE IF NOT EXISTS study_progress(
                      segment INTEGER PRIMARY KEY REFERENCES study_segments(id) ON DELETE CASCADE,
                      attempts INTEGER NOT NULL, reason TEXT NOT NULL)
                    """)
                try db.run("PRAGMA user_version=13")
                fallthrough
            case 13: try migrateWriting(in: db)
                fallthrough
            case 14:
                try db.run("""
                    CREATE TABLE IF NOT EXISTS lesson_permissions(
                        notebook INTEGER PRIMARY KEY REFERENCES notebooks(id) ON DELETE CASCADE,
                        connection TEXT NOT NULL, scope TEXT NOT NULL)
                    """)
                try db.run("PRAGMA user_version=15")
                fallthrough
            case 15: try migrateDocuments(in: db)
                fallthrough
            case 16:
                let columns = try db.query("PRAGMA table_info(document_uses)") { SQLRow($0).text(1) }
                if !columns.contains("declined") { try db.run("ALTER TABLE document_uses ADD COLUMN declined BLOB") }
                try db.run("PRAGMA user_version=17")
                fallthrough
            case 17:
                try db.run("""
                    CREATE TABLE IF NOT EXISTS study_ink_progress(
                        page INTEGER PRIMARY KEY REFERENCES pages(id) ON DELETE CASCADE,
                        revision INTEGER NOT NULL, strokes BLOB NOT NULL)
                    """)
                try db.run("PRAGMA user_version=18")
                fallthrough
            case 18: break
            default: throw StorageError("数据库版本较新，请升级 Encre 后重试")
            }
        }
        connection = db
        return db
    }

    private func migrateSinglePage(in db: Connection) throws {
        let legacy = try db.query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'canvas_page'")
        {
            _ in true
        }
        try db.run(
            """
            CREATE TABLE notebooks (
                id INTEGER PRIMARY KEY, title TEXT NOT NULL, modified REAL NOT NULL, opened INTEGER NOT NULL,
                archived INTEGER NOT NULL DEFAULT 0, last_page INTEGER
            )
            """)
        try db.run(
            """
            CREATE TABLE pages (
                id INTEGER PRIMARY KEY, notebook INTEGER NOT NULL REFERENCES notebooks(id),
                paper TEXT NOT NULL, drawing BLOB, revision INTEGER NOT NULL DEFAULT 0
            )
            """)
        try db.run("CREATE INDEX pages_by_notebook ON pages(notebook)")
        _ = try insertNotebook(title: "我的笔记", paper: legacy.isEmpty ? .dots : .plain, in: db)
        if !legacy.isEmpty {
            // Copy without decoding. Keep the original table untouched for recovery.
            try db.run(
                """
                UPDATE pages SET drawing = (SELECT c.drawing FROM canvas_page AS c WHERE c.id = 1), revision = 1
                WHERE EXISTS(SELECT 1 FROM canvas_page AS c WHERE c.id = 1)
                """)
        }
        try db.run("PRAGMA user_version = 1")
    }
}
