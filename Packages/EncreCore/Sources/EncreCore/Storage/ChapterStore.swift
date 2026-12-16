import Foundation

/// Each observation is independent. Never feed a model's labels into the next
/// segmentation call, so invalidation stops at the edge of the local window.
struct ChapterObservation: Codable, Sendable {
    struct Source: Codable, Equatable, Sendable {
        let id, revision, boundary: Int64
        let recognized: Double?
    }
    let sources: [Source]
    let reading: ChapterReading
    let method: GenerationMethod
    var regions: [[InkTopic]]?

    static func apply(_ records: [OutlineRecord], to pages: inout [OutlinePage]) {
        var votes = [Int64: ChapterInsight]()
        let indices = Dictionary(uniqueKeysWithValues: records.indices.map { (records[$0].stamp.id, $0) })
        let decoder = JSONDecoder()
        for row in records.filter({ $0.observation != nil }).sorted(by: { $0.stamp.reading < $1.stamp.reading }) {
            guard let data = row.observation, let item = try? decoder.decode(Self.self, from: data),
                  let first = item.sources.first, let start = indices[first.id],
                  item.reading.pages.count == item.sources.count, item.sources.count <= 5,
                  start + item.sources.count <= records.count,
                  item.sources.enumerated().allSatisfy({ offset, source in
                      let actual = records[start + offset].stamp
                      return source.id == actual.id && source.revision == actual.revision
                          && source.boundary == actual.boundary && source.recognized == actual.recognized
                  }) else { continue }
            let includesDocument = pages[start..<(start + item.sources.count)].contains(where: \.isPDF)
            for (i, value) in item.reading.pages.enumerated() {
                let id = item.sources[i].id
                let left = i == 0 ? nil : item.sources[i - 1].id
                if let old = votes[id] {
                    if left == nil && old.previous != nil { continue }
                    // A sliding window can forget the premise of a distinct
                    // chapter. Do not erase a witnessed split when the new
                    // observation has lost part of its left-hand evidence.
                    // An equally informed later reading may still correct it.
                    if old.topic.link == .start && value.link == .same && old.precedingCount > i { continue }
                }
                let regions = item.regions.flatMap { $0.count == item.sources.count ? $0[i] : nil } ?? []
                votes[id] = ChapterInsight(topic: value, method: item.method, previous: left,
                                           observation: row.stamp.reading, precedingCount: i, regions: regions,
                                           includesDocument: includesDocument)
            }
        }
        for (id, insight) in votes {
            if let index = indices[id] { pages[index].insight = insight }
        }
    }
}

struct ChapterWindow: Equatable, Sendable {
    let sources: [ChapterObservation.Source]
    let pages: [[String]]
    let tickets: [Int64]
}

extension CanvasStore {
    func migrateChapters(in db: Connection) throws {
        try db.run("""
            CREATE TABLE IF NOT EXISTS chapter_readings(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              page INTEGER NOT NULL UNIQUE REFERENCES pages(id) ON DELETE CASCADE,
              rule TEXT NOT NULL, observation BLOB NOT NULL
            )
            """)
        try db.run("""
            CREATE TABLE IF NOT EXISTS chapter_sources(
              page INTEGER NOT NULL REFERENCES pages(id) ON DELETE CASCADE,
              reading INTEGER NOT NULL REFERENCES chapter_readings(id) ON DELETE CASCADE,
              PRIMARY KEY(page,reading)
            )
            """)
        try db.run("PRAGMA user_version=8")
    }

    /// Erasing a line must also retire cached quotations in adjacent windows.
    /// An indexed lookup stays cheap during a burst of additional strokes.
    func invalidateChapters(for page: Int64, in db: Connection) throws {
        try db.run("""
            DELETE FROM chapter_readings WHERE id IN
              (SELECT reading FROM chapter_sources WHERE page=?)
            """, [.integer(page)])
    }

    /// No whole-notebook read on this path. An empty, unavailable, excluded
    /// or manually separated page ends the window. Do not skip across it.
    func chapterWindow(for job: AnalysisJob, version: OutlineVersion) throws -> ChapterWindow? {
        guard case .learning = job.queue, let rule = version.handwriting, job.pdfIndex == nil else { return nil }
        let db = try database()
        guard try owns(job, in: db, at: .now) else { return nil }
        let book = SQLValue.integer(job.notebookID), page = SQLValue.integer(job.pageID)
        let rows = try db.query("""
            WITH nearby AS (
              SELECT * FROM (SELECT id,revision,folio FROM pages WHERE notebook=? AND folio<=(SELECT folio FROM pages WHERE id=?) ORDER BY folio DESC LIMIT 3)
              UNION ALL
              SELECT * FROM (SELECT id,revision,folio FROM pages WHERE notebook=? AND folio>(SELECT folio FROM pages WHERE id=?) ORDER BY folio LIMIT 2)
            )
            SELECT p.id,p.revision,e.boundary,h.ready,c.id,c.rule FROM nearby p
            LEFT JOIN outline_edits e ON e.page=p.id
            LEFT JOIN chapter_readings c ON c.page=p.id
            LEFT JOIN handwriting_jobs h ON h.page=p.id AND h.rule=? AND h.revision=p.revision
              AND h.state='completed' AND NOT EXISTS(SELECT 1 FROM pdf_pages f WHERE f.page=p.id)
              AND NOT EXISTS(SELECT 1 FROM sample_pages s WHERE s.page=p.id)
            ORDER BY p.folio
            """, [book, page, book, page, .text(rule)]) { stmt in
                let r = SQLRow(stmt)
                return (id: r.integer(0), revision: r.integer(1), boundary: r.integer(2),
                        ready: r.isNull(3) ? nil : r.real(3), ticket: r.integer(4), rule: r.text(5))
            }
        guard let center = rows.firstIndex(where: { $0.id == job.pageID }),
              rows[center].rule != version.chapterRule else { return nil }
        var sources = [ChapterObservation.Source](), pages = [[String]](), tickets = [Int64]()
        func add(_ index: Int) throws -> Bool {
            let row = rows[index]
            guard let ready = row.ready else { return false }
            let text = ChapterReading.excerpt(try outlineInk(page: row.id, revision: row.revision, rule: rule))
            guard !text.isEmpty else { return false }
            let position = index < center ? 0 : sources.count
            sources.insert(.init(id: row.id, revision: row.revision, boundary: row.boundary, recognized: ready), at: position)
            pages.insert(text, at: position)
            tickets.insert(row.ticket, at: position)
            return true
        }
        guard try add(center) else { return nil }
        for i in rows.indices.prefix(center).reversed() {
            guard rows[i + 1].boundary != 1, try add(i) else { break }
        }
        for i in rows.indices.dropFirst(center + 1) {
            guard rows[i].boundary != 1, try add(i) else { break }
        }
        return ChapterWindow(sources: sources, pages: pages, tickets: tickets)
    }

    @discardableResult
    func publish(_ reading: ChapterReading, method: GenerationMethod, window: ChapterWindow,
                 job: AnalysisJob, version: OutlineVersion) throws -> Bool {
        let item = ChapterObservation(sources: window.sources, reading: reading, method: method)
        let data = try JSONEncoder().encode(item)
        return try database().transaction { db in
            guard try chapterWindow(for: job, version: version) == window else { return false }
            try db.run("INSERT OR REPLACE INTO chapter_readings(page,rule,observation) VALUES(?,?,?)",
                       [.integer(job.pageID), .text(version.chapterRule), .blob(data)])
            let readingID = db.insertedID
            for source in window.sources {
                try db.run("INSERT INTO chapter_sources(page,reading) VALUES(?,?)",
                           [.integer(source.id), .integer(readingID)])
            }
            return true
        }
    }
}
