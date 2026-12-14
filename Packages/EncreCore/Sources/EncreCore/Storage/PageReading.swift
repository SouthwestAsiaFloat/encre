import Foundation

/// Only page-local ordinals leave the device. They survive window changes and
/// reopenings. A re-index, a different provider or a new revision invalidates them.
struct PageReading: Codable, Sendable {
    struct Group: Codable, Sendable {
        let conditions: [Int]
        let members: [Int]
    }
    var segments: [Int64]
    var orientation: Data
    var overview: VisualAccess.Reading
    var confirmed: [Int:String] = [:]
    var attempts: [Int:Int] = [:]
    var reusable: [Concept] = []
}

struct PageWindow: Sendable {
    let sources: [StudySlice.Source]
    let orientation: Data
    let cached: PageReading?

    func key(_ source: StudySlice.Source) -> Int? {
        sources.firstIndex { $0.id == source.id }.map { $0 + 1 }
    }
}

extension CanvasStore {
    func pageWindow(_ slice: StudySlice, method: GenerationMethod) throws -> PageWindow? {
        guard let first = slice.sources.first, slice.sources.allSatisfy({ $0.page == first.page }) else { return nil }
        let db = try database()
        try checkRun(slice, in: db)
        let key: [SQLValue] = [.integer(first.page), .integer(first.revision)]
        let rows = try db.query("""
            SELECT id,evidence,status FROM study_segments
            WHERE page=? AND revision=? AND status!='local' ORDER BY position,id LIMIT 113
            """, key) { stmt -> StudySlice.Source in
                let r = SQLRow(stmt)
                return .init(id:r.integer(0),page:first.page,revision:first.revision,
                    evidence:try JSONDecoder().decode(Evidence.self,from:r.data(1)),status:r.text(2))
            }
        guard rows.count <= 112, Set(slice.sources.map(\.id)).isSubset(of:rows.map(\.id)) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let orientation = try encoder.encode(slice.hints)
        var cached = try db.query("SELECT reading FROM study_readings WHERE page=? AND revision=? AND method=?",
                                  key + [.text(method.rawValue)]) { stmt in
            SQLRow(stmt).data(0)
        }.first.flatMap { try? JSONDecoder().decode(PageReading.self,from:$0) }
        if cached?.segments != rows.map(\.id) || cached?.orientation != orientation { cached = nil }
        return PageWindow(sources:rows,orientation:orientation,cached:cached)
    }

    /// The cache is part of the same commit as cards and unmet goals.
    func remember(_ result: StudyResult, for slice: StudySlice, method: GenerationMethod, in db: Connection) throws {
        guard var reading = slice.reading, let first = slice.sources.first else { return }
        let ids = Dictionary(uniqueKeysWithValues:slice.lines.compactMap { line in
            line.source.map { (line.id,$0) }
        })
        let active = Set(slice.lines.filter { !$0.context }.compactMap(\.source))
        for key in active { reading.attempts[key,default:0] += 1 }
        reading.reusable.removeAll { point in
            point.relation?.value.map(active.contains) ?? !active.isDisjoint(with:point.refs)
        }
        for (i,point) in result.points.enumerated() where !result.covered.contains(i+1) {
            if let relation = point.relation?.remapped(ids), let prior = relation.point {
                reading.reusable.append(prior)
            }
        }
        let data = try JSONEncoder().encode(reading)
        guard data.count <= 200_000 else { return }
        try db.run("INSERT OR REPLACE INTO study_readings(page,method,revision,reading) VALUES(?,?,?,?)",
                   [.integer(first.page),.text(method.rawValue),.integer(first.revision),.blob(data)])
    }
}
