import Foundation
import CryptoKit

/// The source file is immutable. Inserted pages, drawn annotations and manual chapter
/// edits stay independent. Only original pages may be sent to a document reader.
public struct DocumentTicket: Equatable, Sendable {
    public let notebook: Int64
    public let pages: [Int64]
    let generation: String
}

struct SavedDocument: Codable {
    let pages: [Int64]
    let index: DocumentIndex
}

extension CanvasStore {
    func migrateDocuments(in db: Connection) throws {
        try db.run("""
            CREATE TABLE IF NOT EXISTS document_indexes(
              notebook INTEGER PRIMARY KEY REFERENCES pdf_books(notebook) ON DELETE CASCADE,
              generation TEXT NOT NULL, format INTEGER NOT NULL,
              catalog BLOB, checksum BLOB
            )
            """)
        try db.run("""
            CREATE TABLE IF NOT EXISTS document_jobs(
              notebook INTEGER PRIMARY KEY REFERENCES pdf_books(notebook) ON DELETE CASCADE,
              authorized TEXT, pictures INTEGER NOT NULL, state TEXT NOT NULL, marks BLOB
            )
            """)
        try db.run("""
            CREATE TABLE IF NOT EXISTS document_uses(
              page INTEGER PRIMARY KEY REFERENCES pages(id) ON DELETE CASCADE, signature BLOB NOT NULL
            )
            """)
        try db.run("PRAGMA user_version=16")
    }

    /// Order is the original physical position. Never include a pasted attachment,
    /// which can be a single selected page of a much larger private file.
    public func documentTicket(in book: Int64) throws -> DocumentTicket? {
        let db = try database()
        let rows = try db.query("""
            SELECT p.id,f.position,c.generation FROM pages p
            JOIN pdf_pages f ON f.page=p.id AND f.attachment IS NULL
            JOIN pdf_books b ON b.notebook=p.notebook
            JOIN notebooks n ON n.id=p.notebook AND n.archived=0
            LEFT JOIN document_indexes c ON c.notebook=n.id
            WHERE n.id=? ORDER BY f.position
            """, [.integer(book)]) { stmt in
            let r = SQLRow(stmt)
            return (r.integer(0), r.integer(1), r.text(2))
        }
        guard let first = rows.first, rows.enumerated().allSatisfy({ $0.offset == $0.element.1 }) else { return nil }
        return DocumentTicket(notebook: book, pages: rows.map(\.0), generation: first.2)
    }

    public func saveDocument(_ result: DocumentIndex, for ticket: DocumentTicket) throws {
        guard result.count == ticket.pages.count, result.valid(),
              result.chapters.allSatisfy({ $0.evidence == .reviewed }) else { throw DocumentPlan.Failure.invalid }
        let data = try JSONEncoder().encode(SavedDocument(pages: ticket.pages, index: result))
        let digest = Data(SHA256.hash(data: data))
        try database().transaction { db in
            try Task.checkCancellation()
            guard try documentTicket(in: ticket.notebook) == ticket else { throw StudyError.outdated }
            try db.run("""
                INSERT INTO document_indexes(notebook,generation,format,catalog,checksum) VALUES(?,?,1,?,?)
                ON CONFLICT(notebook) DO UPDATE SET generation=excluded.generation,
                  format=excluded.format,catalog=excluded.catalog,checksum=excluded.checksum
                """, [.integer(ticket.notebook), .text(UUID().uuidString), .blob(data), .blob(digest)])
            try db.run("UPDATE document_jobs SET state='ready',authorized=NULL WHERE notebook=?", [.integer(ticket.notebook)])
            try reconsiderMarkedPages(in: ticket.notebook, db: db)
        }
    }

    public func clearDocument(in book: Int64) throws {
        try database().run("""
            INSERT INTO document_indexes(notebook,generation,format)
              SELECT notebook,?,1 FROM pdf_books WHERE notebook=?
            ON CONFLICT(notebook) DO UPDATE SET generation=excluded.generation,catalog=NULL,checksum=NULL
            """, [.text(UUID().uuidString), .integer(book)])
    }

    public struct DocumentJob: Sendable {
        public let ticket: DocumentTicket
        public let authorization: UUID?
        public let pictures: Bool
    }

    /// Capture the grant at import. Opening a pre-existing file never upgrades its scope.
    public func pendingDocument(in book: Int64, importedWith connection: UUID? = nil,
                                pictures: Bool = false, deviceAvailable: Bool = false) throws -> DocumentJob? {
        let db = try database()
        guard let ticket = try documentTicket(in: book) else { return nil }
        try db.run("""
            INSERT OR IGNORE INTO document_jobs(notebook,authorized,pictures,state)
            SELECT ?,NULLIF(?,''),?,'pending'
            WHERE NOT EXISTS(SELECT 1 FROM document_indexes WHERE notebook=? AND catalog IS NOT NULL)
            """, [.integer(book), .text(connection?.uuidString ?? ""), .integer(pictures ? 1 : 0), .integer(book)])
        // Waiting for local inference must never re-enable a prior grant. A started
        // cloud request is deliberately absent from the set of resumable work.
        return try db.query("""
            SELECT authorized,pictures FROM document_jobs WHERE notebook=? AND
              (state='pending' OR (state='waitingDevice' AND ?=1 AND authorized IS NULL AND pictures=0))
            """, [.integer(book), .integer(deviceAvailable ? 1 : 0)]) { stmt in
            let row = SQLRow(stmt)
            return DocumentJob(ticket: ticket, authorization: UUID(uuidString: row.text(0)), pictures: row.integer(1) == 1)
        }.first
    }

    /// Keep only navigation metadata. A crashed request can never be recharged on launch.
    public func beginDocument(_ job: DocumentJob, marks: [DocumentIndex.Entry], connection: UUID?,
                              waitingForDevice: Bool = false) throws -> Bool {
        try database().transaction { db in
            try Task.checkCancellation()
            guard try documentTicket(in: job.ticket.notebook) == job.ticket,
                  !waitingForDevice || connection == nil,
                  connection == nil || connection == job.authorization else { return false }
            let state = waitingForDevice ? "waitingDevice" : (connection == nil ? "local" : "requested")
            try db.run("""
                UPDATE document_jobs SET state=?, marks=?, authorized=NULL, pictures=0
                WHERE notebook=? AND state IN ('pending','waitingDevice') AND (?='' OR authorized=?)
                """, [.text(state), .blob(try JSONEncoder().encode(marks)),
                      .integer(job.ticket.notebook), .text(connection?.uuidString ?? ""), .text(connection?.uuidString ?? "")])
            return db.changed
        }
    }

    public func revokeDocumentGrants() throws {
        try database().run("UPDATE document_jobs SET authorized=NULL,pictures=0 WHERE state='pending'")
    }

    /// A new chapter may also resolve a mark that the reader could not interpret
    /// before. Never enroll an unmarked page or create another review card.
    func reconsiderMarkedPages(in book: Int64, db: Connection) throws {
        try reconsiderMarkedPages(in: .integer(book), db: db)
    }

    func reconsiderMarkedPages(in book: SQLValue, db: Connection) throws {
        try db.run("""
            UPDATE learning_jobs SET state='pending',attempts=0,ready=?,message=NULL
            WHERE state='completed' AND page IN (
              SELECT p.id FROM pages p JOIN pdf_pages f ON f.page=p.id AND f.attachment IS NULL
              WHERE p.notebook=? AND p.revision>0
                AND (EXISTS(SELECT 1 FROM study_questions q
                            WHERE q.page=p.id AND q.decision='proposed' AND q.edits=0)
                  OR EXISTS(SELECT 1 FROM document_uses u WHERE u.page=p.id AND u.declined IS NOT NULL))
            )
            """, [.date(.now), book])
    }

    private func savedDocument(_ ticket: DocumentTicket, in db: Connection) throws -> SavedDocument? {
        guard let cache = try db.query("""
            SELECT catalog,checksum FROM document_indexes WHERE notebook=? AND format=1 AND catalog IS NOT NULL
            """, [.integer(ticket.notebook)], map: { (SQLRow($0).data(0), SQLRow($0).data(1)) }).first,
              Data(SHA256.hash(data: cache.0)) == cache.1,
              let result = try? JSONDecoder().decode(SavedDocument.self, from: cache.0),
              result.index.valid(), result.index.count == result.pages.count,
              result.pages == ticket.pages else { return nil }
        return result
    }

    func documentGuide(book: Int64, page: Int64) throws -> DocumentGuide? {
        let db = try database()
        guard let ticket = try documentTicket(in: book), let offset = ticket.pages.firstIndex(of: page) else { return nil }
        let actual = offset + 1
        let document = try savedDocument(ticket, in: db)
        let chapter = document?.index.chapter(at: actual)
        let lower = chapter?.start ?? actual, upper = chapter?.end ?? actual
        let scope = try db.query("""
            SELECT p.id,e.boundary,e.title,f.position FROM pages p
            LEFT JOIN outline_edits e ON e.page=p.id
            LEFT JOIN pdf_pages f ON f.page=p.id AND f.attachment IS NULL
            WHERE p.notebook=? ORDER BY p.folio
            """, [.integer(book)]) { stmt in
            let r = SQLRow(stmt)
            return (id: r.integer(0), edge: r.integer(1), title: r.text(2), position: r.isNull(3) ? nil : Int(r.integer(3)) + 1)
        }
        guard let i = scope.firstIndex(where: { $0.id == page }) else { return nil }
        // Only traverse adjacent original sheets, stopping at manual splits and inserts.
        func joins(_ left: Int, _ right: Int) -> Bool {
            guard left >= 0, right < scope.count, scope[right].edge != 1,
                  let a = scope[left].position, let b = scope[right].position, b == a + 1 else { return false }
            return scope[right].edge == -1 || (a >= lower && b <= upper)
        }
        var head = i
        while joins(head - 1, head) { head -= 1 }
        let manual = scope[head].edge == 1
        let title = manual ? scope[head].title : chapter?.title
        let from = scope[head].position ?? actual
        let section = chapter?.sections.last { $0.page <= actual && $0.page >= from }?.title
        var hint: String?
        // A verified exclusion (cover, index, appendix) must also silence an old bookmark.
        if document == nil && !manual {
            let raw = try db.query("SELECT marks FROM document_jobs WHERE notebook=? AND marks IS NOT NULL",
                                   [.integer(book)]) { SQLRow($0).data(0) }.first
            let marks = raw.flatMap { try? JSONDecoder().decode([DocumentIndex.Entry].self, from: $0) } ?? []
            hint = marks.filter { $0.page > 0 && $0.page <= actual && DocumentIndex.validTitle($0.title) }
                .max { ($0.page, $0.depth) < ($1.page, $1.depth) }?.title
        }
        let previous = joins(i - 1, i) ? scope[i - 1].id : nil
        let next = joins(i, i + 1) ? scope[i + 1].id : nil
        var guide = DocumentGuide(physical: actual, title: title, section: section, bookmark: hint,
                                  previous: previous, next: next)
        // A page by itself can still refer to nearby original material. Keep these
        // references separate: they never change which chapter a page belongs to.
        guard previous == nil, next == nil, !manual else { return guide }
        if let chapter {
            guard document?.index.fromExcerpts == true, chapter.start == chapter.end else { return guide }
        } else {
            guard document == nil, ticket.generation.isEmpty,
                  try db.query("""
                      SELECT 1 FROM document_jobs WHERE notebook=? AND state IN ('local','requested')
                      """, [.integer(book)], map: { _ in true }).first == true else { return guide }
        }
        func candidate(_ offset: Int) -> Int64? {
            let j = i + offset
            guard scope.indices.contains(j), scope[max(i, j)].edge != 1,
                  scope[j].position == actual + offset else { return nil }
            if let document, document.index.chapter(at: actual + offset) == nil { return nil }
            return scope[j].id
        }
        guide.possiblePrevious = candidate(-1)
        guide.possibleNext = candidate(1)
        return guide
    }

    func documentUse(_ guide: DocumentGuide, on page: Int64) throws -> (unchanged: Bool, declined: Set<Data>) {
        let signature = try guide.signature()
        let prior = try database().query("SELECT signature,declined FROM document_uses WHERE page=?", [.integer(page)]) {
            let row = SQLRow($0)
            return (row.data(0), row.isNull(1) ? nil : row.data(1))
        }.first
        guard let prior, prior.0 == signature else { return (false, []) }
        return (true, prior.1.flatMap { try? JSONDecoder().decode(Set<Data>.self, from: $0) } ?? [])
    }
}

struct DocumentGuide: Codable, Sendable, Equatable {
    let physical: Int
    let title, section, bookmark: String?
    let previous, next: Int64?
    var possiblePrevious, possibleNext: Int64?
    var before: Int64? { previous ?? possiblePrevious }
    var after: Int64? { next ?? possibleNext }

    func signature() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(self)))
    }
}
