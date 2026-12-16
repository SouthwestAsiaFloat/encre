import Foundation

/// A foreground grant includes the revisions already committed when study opened.
/// Keep dependency stamps independent of the recognition job's short-lived lease.
struct InkBatch: Equatable, Sendable {
    struct Stamp: Equatable, Sendable {
        let source: ChapterObservation.Source
        let name: String
        let ticket: Int64
    }
    let book: Int64
    let stamps: [Stamp]
    let focus: Int
    let input: InkChapters
    var page: Int64 { stamps[focus].source.id }
}

extension CanvasStore {
    private func chapterRows(_ book: Int64, _ version: OutlineVersion, in db: Connection) throws
        -> [(InkBatch.Stamp?, Data?)] {
        guard let rule = version.chapterInk else { return [] }
        return try db.query("""
            SELECT p.id,p.revision,e.boundary,h.ready,e.title,c.id,c.observation
            FROM pages p JOIN notebooks n ON n.id=p.notebook
            LEFT JOIN outline_edits e ON e.page=p.id
            LEFT JOIN chapter_readings c ON c.page=p.id AND c.rule=?
            LEFT JOIN handwriting_jobs h ON h.page=p.id AND h.revision=p.revision
              AND h.rule=? AND h.state='completed' AND h.matches>0
              AND NOT EXISTS (SELECT 1 FROM sample_pages WHERE page=p.id)
              AND NOT EXISTS (SELECT 1 FROM pdf_pages WHERE page=p.id)
            WHERE n.archived=0 AND n.id=? ORDER BY p.folio
            """, [.text(version.chapterRule), .text(rule), .integer(book)]) { stmt in
            let row = SQLRow(stmt)
            guard !row.isNull(3) else { return (nil, nil) }
            let source = ChapterObservation.Source(id: row.integer(0), revision: row.integer(1),
                                                    boundary: row.integer(2), recognized: row.real(3))
            return (.init(source: source, name: row.text(4), ticket: row.integer(5)),
                    row.isNull(6) ? nil : row.data(6))
        }
    }

    func nextInkBatch(in book: Int64, version: OutlineVersion, revisions: [Int64: Int64],
                      method: GenerationMethod, priority: Int64? = nil, ignoring: Set<Int64> = []) throws -> InkBatch? {
        guard let rule = version.chapterInk else { return nil }
        let rows = try chapterRows(book, version, in: database())
        let stamps = rows.map { row -> InkBatch.Stamp? in
            guard let s = row.0, revisions[s.source.id] == s.source.revision else { return nil }
            return s
        }
        var seen = Set<Int64>()
        let decoder = JSONDecoder()
        for (i, row) in rows.enumerated() {
            guard let data = row.1, let obs = try? decoder.decode(ChapterObservation.self, from: data),
                  obs.method == method, !obs.sources.isEmpty, obs.sources.count <= 5,
                  obs.sources.count == obs.reading.pages.count, let center = stamps[i],
                  let offset = obs.sources.firstIndex(where: { $0.id == center.source.id }),
                  i >= offset, i - offset + obs.sources.count <= stamps.count,
                  obs.sources.enumerated().allSatisfy({ stamps[i - offset + $0.offset]?.source == $0.element })
            else { continue }
            for (j, source) in obs.sources.enumerated() {
                let k = i - offset + j
                if j == 0 && k > 0 && stamps[k - 1] != nil && source.boundary != 1 { continue }
                if obs.reading.pages[j].link != .unsure { seen.insert(source.id) }
            }
        }
        var order = Array(stamps.indices.reversed())
        if let priority, let i = order.firstIndex(where: { stamps[$0]?.source.id == priority }) {
            order.insert(order.remove(at: i), at: 0)
        }
        for center in order {
            try Task.checkCancellation()
            guard let target = stamps[center], !seen.contains(target.source.id),
                  !ignoring.contains(target.source.id) else { continue }
            var selected = [InkBatch.Stamp](), pages = [[Fragment]]()
            func include(_ i: Int) throws -> Bool {
                guard let stamp = stamps[i] else { return false }
                let fragments = try outlineInk(page: stamp.source.id, revision: stamp.source.revision, rule: rule)
                    .filter { ChapterReading.eligible($0.text, limit: 420) }
                guard !fragments.isEmpty else { return false }
                let index = i < center ? 0 : pages.count
                var trial = pages
                trial.insert(fragments, at: index)
                // Shrink the neighbourhood instead of cutting a page in the middle.
                guard (try? InkChapters(lines: trial).turn()) != nil else { return false }
                pages = trial
                selected.insert(stamp, at: index)
                return true
            }
            guard try include(center) else { continue }
            let before = max(2, 4 - (stamps.count - center - 1))
            for i in (max(0, center - before)..<center).reversed() {
                guard stamps[i + 1]?.source.boundary != 1, try include(i) else { break }
                // An unchanged page already read with its own predecessor is a sufficient
                // left anchor. Reopen the earlier evidence only if its sources change.
                if let stamp = stamps[i], seen.contains(stamp.source.id) { break }
            }
            let focus = pages.count - 1
            for i in (center + 1)..<min(stamps.count, center + 6 - pages.count) {
                guard stamps[i]?.source.boundary != 1, try include(i) else { break }
                if let stamp = stamps[i], seen.contains(stamp.source.id) { break }
            }
            return InkBatch(book: book, stamps: selected, focus: focus, input: InkChapters(lines: pages))
        }
        return nil
    }

    func current(_ batch: InkBatch, version: OutlineVersion) throws -> Bool {
        let rows = try chapterRows(batch.book, version, in: database())
        guard let first = rows.firstIndex(where: { $0.0 == batch.stamps.first }),
              first + batch.stamps.count <= rows.count else { return false }
        return batch.stamps.enumerated().allSatisfy { i, expected in rows[first + i].0 == expected }
    }

    func publishInk(_ batch: InkBatch, answer: String, method: GenerationMethod,
                    version: OutlineVersion) throws -> Bool {
        var regions: [[InkTopic]]?
        let reading: ChapterReading
        if method == .deepSeek {
            let result = try batch.input.checked(answer)
            reading = try batch.input.reading(result)
            regions = result.pages.enumerated().map { i, page in
                page.groups.map { group in
                    InkTopic(title: group.title, anchors: group.rows.map { batch.input.lines[i][$0 - 1] })
                }
            }
        } else {
            reading = try ChapterReading.checked(answer, against: batch.input.lines.map { $0.map(\.text) })
        }
        guard !reading.pages.contains(where: { $0.link == .unsure }) else { return false }
        let item = ChapterObservation(sources: batch.stamps.map(\.source), reading: reading,
                                      method: method, regions: regions)
        let data = try JSONEncoder().encode(item)
        return try database().transaction { db in
            try Task.checkCancellation()
            guard try current(batch, version: version) else { return false }
            try db.run("INSERT OR REPLACE INTO chapter_readings(page,rule,observation) VALUES(?,?,?)",
                       [.integer(batch.page), .text(version.chapterRule), .blob(data)])
            let ticket = db.insertedID
            for stamp in batch.stamps {
                try db.run("INSERT INTO chapter_sources(page,reading) VALUES(?,?)",
                           [.integer(stamp.source.id), .integer(ticket)])
            }
            return true
        }
    }
}
