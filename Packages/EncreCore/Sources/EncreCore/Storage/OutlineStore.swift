import Foundation

/// Derived descriptions and user decisions have different lifetimes.
extension CanvasStore {
    func migrateOutline(in db: Connection) throws {
        try db.run(
            """
            CREATE TABLE outline_books(
                notebook INTEGER PRIMARY KEY REFERENCES pdf_books(notebook) ON DELETE CASCADE
            )
            """)
        try db.run(
            """
            CREATE TABLE outline_edits(
                page INTEGER PRIMARY KEY REFERENCES pages(id) ON DELETE CASCADE,
                boundary INTEGER NOT NULL CHECK(boundary IN (-1,1)), title TEXT NOT NULL
            )
            """)
        try createTextQueue("outline_jobs", in: db)
        try db.run("ALTER TABLE outline_jobs ADD COLUMN digest BLOB")
        try db.run("CREATE INDEX outline_by_state ON outline_jobs(state,ready)")
        try createOutlineView(in: db)
        try db.run("PRAGMA user_version=5")
    }

    func createOutlineView(in db: Connection) throws {
        try db.run(
            """
            CREATE VIEW active_outline AS
            SELECT p.id AS page,p.notebook,p.revision,n.title,n.opened
            FROM pages p JOIN notebooks n ON n.id=p.notebook
            WHERE n.archived=0 AND NOT EXISTS(SELECT 1 FROM sample_pages s WHERE s.page=p.id)
              AND (p.revision>0 OR (EXISTS(SELECT 1 FROM pdf_pages f WHERE f.page=p.id)
                  AND EXISTS(SELECT 1 FROM outline_books b WHERE b.notebook=p.notebook)))
            """)
    }

    func outlineInk(_ job: AnalysisJob) throws -> [Fragment] {
        guard case .outline(_, let rule?) = job.queue, job.revision > 0 else { return [] }
        return try outlineInk(page: job.pageID, revision: job.revision, rule: rule)
    }

    func outlineInk(page: Int64, revision: Int64, rule: String) throws -> [Fragment] {
        return try database().query(
            """
            SELECT l.content,l.x,l.y,l.width,l.height FROM handwriting_lines l
            JOIN handwriting_jobs j ON l.page=j.page AND l.rule=j.rule
            WHERE j.page=? AND j.rule=? AND j.revision=? AND j.state='completed' AND l.search_key!=''
            ORDER BY l.y,l.x,l.id
            """, [.integer(page), .text(rule), .integer(revision)]
        ) { stmt in
            let row = SQLRow(stmt)
            guard
                let rect = PageRegion(
                    x: row.real(1), y: row.real(2), width: row.real(3), height: row.real(4))
            else { throw StorageError("目录原文位置无效") }
            return Fragment(row.text(0), at: rect)
        }
    }

    @discardableResult
    func finishOutline(_ job: AnalysisJob, digest: PageDigest?, at now: Date) throws -> Bool {
        let blob = try JSONEncoder().encode(digest)
        return try database().transaction { db in
            guard case .outline = job.queue, try owns(job, in: db, at: now) else { return false }
            try db.run(
                """
                UPDATE outline_jobs SET state='completed',lease=NULL,lease_until=NULL,message=NULL,
                    matches=?,digest=? WHERE page=?
                """, [.integer(digest == nil ? 0 : 1), .blob(blob), .integer(job.pageID)],
                requireChange: true)
            return true
        }
    }

    /// Only indexing reads unannotated PDF pages. This action must never enroll them for question generation.
    public func setFullOutline(_ enabled: Bool, notebookID: Int64) throws {
        try database().transaction { db in
            if enabled {
                try db.run(
                    """
                    INSERT OR IGNORE INTO outline_books(notebook)
                    SELECT p.notebook FROM pages p JOIN notebooks n ON n.id=p.notebook JOIN pdf_pages f ON f.page=p.id
                    WHERE n.id=? AND n.archived=0
                    """, [.integer(notebookID)])
            } else {
                try db.run("DELETE FROM outline_books WHERE notebook=?", [.integer(notebookID)])
                try db.run(
                    """
                    DELETE FROM outline_jobs WHERE page IN (SELECT id FROM pages WHERE notebook=? AND revision=0)
                    """, [.integer(notebookID)])
            }
        }
    }

    /// Drop leases and derived text only. Retain the unmodified PDF, page layout and user boundaries.
    public func rebuildOutline(notebookID: Int64, failedOnly: Bool) throws {
        try database().transaction { db in
            if failedOnly {
                // A corrupt or obsolete encoded record appears as failed in the UI even if the job finished.
                let decoder = JSONDecoder()
                let broken = try db.query(
                    """
                    SELECT j.page,j.state,j.digest FROM outline_jobs j JOIN pages p ON p.id=j.page
                    WHERE p.notebook=? AND j.state IN ('completed','failed')
                    """, [.integer(notebookID)]
                ) { stmt -> Int64? in
                    let row = SQLRow(stmt)
                    if row.text(1) == "failed" { return row.integer(0) }
                    do {
                        _ = try decoder.decode(PageDigest?.self, from: row.data(2))
                        return nil
                    } catch { return row.integer(0) }
                }
                for case let page? in broken {
                    try db.run("DELETE FROM outline_jobs WHERE page=?", [.integer(page)])
                }
            } else {
                try db.run(
                    "DELETE FROM outline_jobs WHERE page IN (SELECT id FROM pages WHERE notebook=?)",
                    [.integer(notebookID)])
            }
            try db.run(
                """
                UPDATE handwriting_jobs SET state='pending', attempts=0,ready=?,message=NULL
                WHERE state='failed' AND page IN (SELECT id FROM pages WHERE notebook=?)
                """, [.date(.now), .integer(notebookID)])
        }
    }

    public func setChapter(_ boundary: ChapterBoundary, at pageID: Int64, title: String = "") throws {
        let name = PageIndexer.clean(title)
        guard name.count <= 80 else { throw StorageError("章节名称最多 80 个字符") }
        try database().transaction { db in
            let page = SQLValue.integer(pageID)
            guard
                let number = try db.query(
                    "SELECT page_number FROM study_pages WHERE page=?", [page],
                    map: { SQLRow($0).integer(0) }
                ).first, boundary != .join || number > 1
            else { throw StorageError("找不到可以合并的上一页") }
            if let book = try db.query("""
                SELECT p.notebook FROM pages p JOIN pdf_pages f ON f.page=p.id AND f.attachment IS NULL
                WHERE p.id=?
                """, [page], map: { SQLRow($0).integer(0) }).first {
                try reconsiderMarkedPages(in: book, db: db)
            }
            if boundary == .automatic {
                try db.run("DELETE FROM outline_edits WHERE page=?", [page])
            } else {
                try db.run(
                    """
                    INSERT INTO outline_edits(page,boundary,title) VALUES(?,?,?)
                    ON CONFLICT(page) DO UPDATE SET boundary=excluded.boundary,
                        title=CASE WHEN excluded.boundary=-1 THEN outline_edits.title ELSE excluded.title END
                    """, [page, .integer(Int64(boundary.rawValue)), .text(boundary == .start ? name : "")])
            }
        }
    }

    public nonisolated func outline(notebookID: Int64, version: OutlineVersion) async throws
        -> NotebookOutline
    {
        let (pages, full, _) = try await readOutline(notebookID: notebookID, version: version)
        try Task.checkCancellation()
        let result = await outlineProjector.build(
            book: notebookID, rule: version.rule, pages: pages, full: full)
        try Task.checkCancellation()
        return result
    }

    nonisolated func readOutline(notebookID: Int64, version: OutlineVersion) async throws -> (
        [OutlinePage], Bool, [ChapterSnapshot.Entry]
    ) {
        let (rows, full) = try await outlineRecords(notebookID: notebookID, version: version)
        try Task.checkCancellation()
        let pages = await outlineProjector.decode(book: notebookID, rows: rows)
        return (pages, full, rows.map { $0.stamp })
    }

    /// Only copy SQLite values on the writing actor. Decode on the projection
    /// actor to keep a cold catalogue read out of the save path.
    private func outlineRecords(notebookID: Int64, version: OutlineVersion) throws -> ([OutlineRecord], Bool) {
        let db = try database()
        var full = false
        let entries = try db.query(
            """
            SELECT p.id,p.revision,n.title,f.page,s.page,b.notebook,e.boundary,e.title,
                   o.state,o.digest,h.state,o.ready,CASE WHEN h.state='completed' THEN h.ready END,c.id,c.observation
            FROM pages p JOIN notebooks n ON n.id=p.notebook
            LEFT JOIN pdf_pages f ON f.page=p.id
            LEFT JOIN sample_pages s ON s.page=p.id
            LEFT JOIN outline_books b ON b.notebook=p.notebook
            LEFT JOIN outline_edits e ON e.page=p.id
            LEFT JOIN outline_jobs o ON o.page=p.id AND o.rule=? AND o.revision=p.revision
            LEFT JOIN handwriting_jobs h ON h.page=p.id AND h.rule=? AND h.revision=p.revision
            LEFT JOIN chapter_readings c ON c.page=p.id AND c.rule=?
            WHERE n.id=? AND n.archived=0 ORDER BY p.folio
            """, [.text(version.rule), .text(version.chapterInk ?? ""), .text(version.chapterRule), .integer(notebookID)]
        ) { stmt in
            let row = SQLRow(stmt)
            let id = row.integer(0)
            let revision = row.integer(1)
            let stamp = ChapterSnapshot.Entry(
                id: id, revision: revision, boundary: row.integer(6), title: row.text(7),
                indexed: row.text(8) == "completed" ? row.real(11) : nil,
                recognized: row.isNull(12) ? nil : row.real(12), reading: row.integer(13))
            let pdf = !row.isNull(3)
            full = !row.isNull(5)
            let state: OutlinePage.State
            if !row.isNull(4) {
                state = .sample
            } else if !pdf && revision == 0 {
                state = .empty
            } else if pdf && revision == 0 && !full {
                state = .excluded
            } else if !pdf && version.handwriting == nil {
                state = .unsupported
            } else if row.text(8) == "failed" || row.text(10) == "failed" {
                state = .failed
            } else if row.text(8) == "completed" {
                state = .ready
            } else {
                state = .processing
            }
            return OutlineRecord(stamp: stamp, notebook: row.text(2), pdf: pdf, state: state,
                                 data: state == .ready ? row.data(9) : nil, observation: row.isNull(14) ? nil : row.data(14))
        }
        guard !entries.isEmpty else { throw StorageError("笔记本已归档或不存在") }
        return (entries, full)
    }
}

struct OutlineRecord: Sendable {
    let stamp: ChapterSnapshot.Entry
    let notebook: String
    let pdf: Bool
    let state: OutlinePage.State
    let data: Data?
    let observation: Data?
}
