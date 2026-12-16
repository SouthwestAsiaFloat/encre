import CryptoKit
import Foundation

/// A local fingerprint of the last successfully studied drawing, never a model input.
struct StudyProgress: Sendable {
    struct Stamp: Codable, Sendable {
        let id: UUID
        let region: PageRegion
        let digest: Data
        var stroke: InkStroke { InkStroke(id: id, region: region, geometry: digest) }
    }

    let page, revision: Int64
    let stamps: [Stamp]

    init(page: Int64, revision: Int64, strokes: [InkStroke]) {
        self.page = page
        self.revision = revision
        stamps = strokes.map { Stamp(id: $0.id, region: $0.region, digest: Data(SHA256.hash(data: $0.geometry))) }
    }

    func delta(from earlier: [Stamp]) -> InkDelta {
        InkDelta(before: earlier.map(\.stroke), now: stamps.map(\.stroke))
    }
}

extension CanvasStore {
    func previousInk(_ page: Int64) throws -> [StudyProgress.Stamp] {
        let raw = try database().query("SELECT strokes FROM study_ink_progress WHERE page=?", [.integer(page)]) {
            SQLRow($0).data(0)
        }.first
        return try raw.map { try JSONDecoder().decode([StudyProgress.Stamp].self, from: $0) } ?? []
    }

    func studiedRevisions(_ book: Int64) throws -> [Int64: Int64] {
        let pairs = try database().query("""
            SELECT s.page,s.revision FROM study_ink_progress s JOIN study_pages a ON a.page=s.page WHERE a.notebook=?
            """, [.integer(book)]) { (SQLRow($0).integer(0), SQLRow($0).integer(1)) }
        return Dictionary(uniqueKeysWithValues: pairs)
    }

    func remember(_ progress: StudyProgress, in db: Connection) throws {
        try db.run("""
            INSERT OR REPLACE INTO study_ink_progress(page,revision,strokes)
            SELECT page,revision,? FROM study_pages WHERE page=? AND revision=?
            """, [.blob(try JSONEncoder().encode(progress.stamps)), .integer(progress.page),
                  .integer(progress.revision)], requireChange: true)
    }

    func rememberHandwriting(_ items: [StudyProgress]) throws {
        try database().transaction { db in
            for progress in items {
                try Task.checkCancellation()
                try remember(progress, in: db)
            }
        }
    }

    func awaitingLocalStudy(_ pages: [Int64: Int64]) throws -> Bool {
        let db = try database()
        for (id, revision) in pages {
            let state = try db.query("SELECT state FROM learning_jobs WHERE page=? AND revision=?",
                                     [.integer(id), .integer(revision)]) { SQLRow($0).text(0) }.first
            if state == "failed" { throw StudyError.notReady }
            if state != "completed" { return true }
        }
        return false
    }

    /// Foreground inference does not own or extend the worker's lease. Publish
    /// only after local processing, once, for exactly the same current snapshot.
    func finishVisual(_ progress: StudyProgress, book: Int64, drafts: [StudyDraft],
                      snapshot: ChapterSnapshot) throws {
        try database().transaction { db in
            try Task.checkCancellation()
            let page = SQLValue.integer(progress.page), revision = SQLValue.integer(progress.revision)
            guard try snapshot.isCurrent(book: book, in: db),
                  let rule = try db.query("""
                    SELECT j.rule FROM learning_jobs j JOIN study_pages a ON a.page=j.page
                    JOIN pdf_pages f ON f.page=j.page
                    WHERE j.page=? AND j.revision=? AND j.revision=a.revision AND j.state='completed'
                      AND a.notebook=? AND NOT EXISTS (SELECT 1 FROM study_ink_progress s
                        WHERE s.page=j.page AND s.revision>=j.revision)
                    """, [page, revision, .integer(book)], map: { SQLRow($0).text(0) }).first
            else { throw StudyError.outdated }
            // A successful read supersedes temporary local proposals only.
            // A user decision or edit made while the request was in flight wins.
            try db.run("""
                DELETE FROM study_questions WHERE page=? AND revision=? AND decision='proposed'
                  AND edits=0 AND item_key NOT LIKE 'visual/%'
                """, [page, revision])
            _ = try publishDrafts(drafts, page: page, revision: revision, rule: .text(rule),
                                  printed: true, visual: true, in: db)
            try remember(progress, in: db)
            try db.run("""
                UPDATE learning_jobs SET matches=(SELECT count(*) FROM study_questions
                    WHERE page=? AND revision=? AND decision!='dismissed') WHERE page=?
                """, [page, revision, page])
        }
    }
}
