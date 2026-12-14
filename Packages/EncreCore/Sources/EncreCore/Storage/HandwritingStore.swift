import Foundation

extension CanvasStore {
    func migrateHandwriting(in db: Connection) throws {
        try db.run(
            """
            CREATE VIEW active_handwriting AS
            SELECT p.id AS page, p.revision, p.notebook, n.title, n.opened
            FROM pages p JOIN notebooks n ON n.id = p.notebook
            WHERE n.archived = 0 AND p.revision > 0
                  AND NOT EXISTS (SELECT 1 FROM sample_pages s WHERE s.page = p.id)
            """)
        try createTextQueue("handwriting_jobs", in: db)
        try db.run(
            """
            CREATE TABLE handwriting_lines (
                id INTEGER PRIMARY KEY AUTOINCREMENT, page INTEGER NOT NULL REFERENCES handwriting_jobs(page)
                    ON DELETE CASCADE,
                rule TEXT NOT NULL, recognized_revision INTEGER NOT NULL, signature BLOB NOT NULL,
                x REAL NOT NULL, y REAL NOT NULL, width REAL NOT NULL, height REAL NOT NULL,
                content TEXT NOT NULL, search_key TEXT NOT NULL
            )
            """)
        try db.run("CREATE INDEX handwriting_by_state ON handwriting_jobs(state, ready)")
        try db.run("CREATE INDEX handwriting_by_page ON handwriting_lines(page)")
        try db.run("PRAGMA user_version = 3")
    }

    func createTextQueue(_ table: String, in db: Connection) throws {
        try db.run(
            """
            CREATE TABLE \(table) (
                page INTEGER PRIMARY KEY REFERENCES pages(id),
                revision INTEGER NOT NULL, rule TEXT NOT NULL,
                state TEXT NOT NULL CHECK (state IN ('pending','running','completed','failed')),
                attempts INTEGER NOT NULL DEFAULT 0, ready REAL NOT NULL,
                lease TEXT, lease_until REAL, message TEXT, matches INTEGER NOT NULL DEFAULT 0,
                CHECK ((state = 'running') = (lease IS NOT NULL AND lease_until IS NOT NULL))
            )
            """)
    }

    /// Read only the previous membership of this page. Empty recognition results are reusable too.
    func previousLines(for job: AnalysisJob) throws -> [Data: Int64] {
        let rows = try database().query(
            "SELECT signature, id FROM handwriting_lines WHERE page = ? AND rule = ?",
            [.integer(job.pageID), job.queue.rule]
        ) { stmt in (SQLRow(stmt).data(0), SQLRow(stmt).integer(1)) }
        return Dictionary(rows, uniquingKeysWith: { first, _ in first })
    }

    /// Long pages can span a lease. Check between recognition calls, stopping early on an edit.
    func continueRecognition(_ job: AnalysisJob, at now: Date) throws -> Bool {
        let db = try database()
        guard try owns(job, in: db, at: now) else { return false }
        try db.run(
            """
            UPDATE \(job.queue.jobs) SET lease_until = ?
            WHERE page = ? AND lease = ? AND lease_until < ?
            """,
            [
                .date(now.addingTimeInterval(Self.leaseDuration)), .integer(job.pageID),
                .text(job.lease), .date(now.addingTimeInterval(Self.leaseDuration / 2)),
            ])
        return true
    }

    /// Current provenance is the revision of the completed job. Keep unchanged rows and their creation
    /// revisions intact. A claim from a different revision, engine, lease or archive epoch cannot publish.
    @discardableResult
    func finishHandwriting(
        _ job: AnalysisJob, removed: [Int64], added: [RecognizedLine], at now: Date
    ) throws -> Bool {
        try database().transaction { db in
            guard case .handwriting = job.queue, try owns(job, in: db, at: now) else { return false }
            try db.run(
                "DELETE FROM handwriting_lines WHERE page = ? AND rule != ?",
                [.integer(job.pageID), job.queue.rule])
            for id in removed {
                try db.run(
                    "DELETE FROM handwriting_lines WHERE page = ? AND id = ?",
                    [.integer(job.pageID), .integer(id)])
            }
            for item in added {
                let box = item.line.region
                try db.run(
                    """
                    INSERT INTO handwriting_lines
                        (page, rule, recognized_revision, signature, x, y, width, height, content, search_key)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .integer(job.pageID), job.queue.rule, .integer(job.revision),
                        .blob(item.line.signature),
                        .real(box.x), .real(box.y), .real(box.width), .real(box.height),
                        .text(item.text), .text(item.text.searchKey),
                    ])
            }
            try db.run(
                """
                UPDATE handwriting_jobs SET state = 'completed', lease = NULL, lease_until = NULL,
                    matches = (SELECT count(*) FROM handwriting_lines WHERE page = ? AND search_key != '')
                WHERE page = ?
                """, [.integer(job.pageID), .integer(job.pageID)], requireChange: true)
            try db.run(
                """
                UPDATE question_links SET revision=? WHERE page=? AND EXISTS(
                   SELECT 1 FROM handwriting_lines l WHERE l.page=question_links.page
                   AND l.signature=question_links.signature AND l.content=question_links.content)
                """, [.integer(job.revision), .integer(job.pageID)])
            return true
        }
    }

    public func searchHandwriting(_ query: String, rule: String) throws -> HandwritingSearch {
        let db = try database()
        let key = query.searchKey
        let matches: [HandwritingMatch] =
            key.isEmpty
            ? []
            : try db.query(
                """
                SELECT l.id, l.content, a.notebook, a.title, a.page,
                       (SELECT count(*) FROM pages p WHERE p.notebook = a.notebook AND p.id <= a.page),
                       a.revision, l.x, l.y, l.width, l.height
                FROM handwriting_lines l JOIN active_handwriting a ON a.page = l.page
                    JOIN handwriting_jobs j ON j.page = a.page AND j.revision = a.revision AND j.rule = l.rule
                WHERE j.state = 'completed' AND j.rule = ? AND instr(l.search_key, ?) > 0
                ORDER BY a.opened DESC, a.page, l.y, l.x
                """, [.text(rule), .text(key)]
            ) { stmt in
                let row = SQLRow(stmt)
                guard
                    let box = PageRegion(
                        x: row.real(7), y: row.real(8), width: row.real(9), height: row.real(10))
                else { throw StorageError("手写正文位置无效") }
                return HandwritingMatch(
                    id: row.integer(0),
                    source: SourceLocation(
                        notebookID: row.integer(2), notebookTitle: row.text(3), pageID: row.integer(4),
                        pageNumber: Int(row.integer(5)), revision: row.integer(6),
                        currentRevision: row.integer(6),
                        region: box),
                    text: row.text(1))
            }
        let counts =
            try db.query(
                """
                SELECT count(*), count(CASE WHEN j.state = 'failed' THEN 1 END)
                FROM active_handwriting a LEFT JOIN handwriting_jobs j
                    ON j.page = a.page AND j.revision = a.revision AND j.rule = ?
                WHERE j.state IS NULL OR j.state != 'completed'
                """, [.text(rule)]
            ) { stmt in (Int(SQLRow(stmt).integer(0)), Int(SQLRow(stmt).integer(1))) }.first ?? (0, 0)
        return HandwritingSearch(matches: matches, pendingPages: counts.0 - counts.1, failedPages: counts.1)
    }

    /// Discard only derived text and its lease. The next request reads the same editable drawing.
    public func resetHandwriting(pageID: Int64) throws {
        try database().transaction { db in
            try invalidateChapters(for: pageID, in: db)
            try db.run("DELETE FROM handwriting_jobs WHERE page = ?", [.integer(pageID)])
            try db.run("DELETE FROM learning_jobs WHERE page = ?", [.integer(pageID)])
            try db.run("DELETE FROM outline_jobs WHERE page = ?", [.integer(pageID)])
        }
    }

    public func retryHandwriting() throws {
        try database().run(
            """
            UPDATE handwriting_jobs SET state = 'pending', attempts = 0, ready = ?, message = NULL
            WHERE state = 'failed' AND page IN (SELECT page FROM active_handwriting)
            """, [.date(.now)])
    }
}
