import Foundation
import Testing

@testable import EncreCore

let baseline = Date(timeIntervalSince1970: 1_800_000_000)

func withStudyStore(_ body: (CanvasStore, URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "canvas.sqlite3")
    try await body(CanvasStore(databaseURL: url), url)
}

func samplePage(_ store: CanvasStore) async throws -> Int64 {
    let book = try await store.createSampleNotebook(drawing: Data([1, 2]))
    return try #require(try await store.pages(in: book).first?.id)
}

func claim(_ store: CanvasStore, at time: Date = baseline) async throws -> AnalysisJob {
    let step = try await store.nextAnalysis(at: time, settle: 0)
    guard case .run(let job) = step else { throw TestError.noJob }
    return job
}

enum TestError: Error { case noJob, timeout, snapshot }

func completeSample(_ store: CanvasStore) async throws -> [StudyQuestion] {
    _ = try await samplePage(store)
    let job = try await claim(store)
    #expect(try await store.finish(job, drafts: LocalSample.items, at: baseline))
    return try await store.studyOverview().suggestions
}

func mask(_ content: Data) throws -> InkSnapshot {
    var pixels = Data(repeating: 0, count: 100 * 100)
    if content.contains(1) { pixels[2050] = 255 }
    if content.contains(2) { pixels[4050] = 255 }
    if content.contains(3) { pixels[2060] = 255 }
    if content.contains(4) { pixels[8050] = 255 }
    return try #require(InkSnapshot(width: 100, height: 100, alpha: pixels))
}

func eventually(_ condition: () async throws -> Bool) async throws {
    let limit = ContinuousClock.now.advanced(by: .seconds(4))
    while try await !condition() {
        guard ContinuousClock.now < limit else { throw TestError.timeout }
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// Rebuild the old parent constraint and all three dependent tables before opening with the new store.
extension CanvasStore {
    func restore05Schema() throws {
        try database().transaction { db in
            try db.run("ALTER TABLE learning_jobs DROP COLUMN lesson")
            try db.run("DROP TABLE point_sources")
            try db.run("DROP TABLE review_points")
            try db.run("DROP VIEW active_outline")
            for name in ["outline_edits", "outline_books", "outline_jobs"] {
                try db.run("DROP TABLE \(name)")
            }
            try db.run("PRAGMA user_version=4")
        }
    }

    func restoreLegacyStudySchema() throws {
        try restore05Schema()
        try database().transaction { db in
            try db.run("DROP VIEW active_learning")
            for name in ["question_links", "learning_jobs", "learning_pages", "pdf_pages", "pdf_books"] {
                try db.run("DROP TABLE \(name)")
            }
            try db.run("DROP VIEW study_pages")
            try db.run("DROP INDEX review_events_by_date")
            for name in ["study_questions", "review_cards", "review_events"] {
                try db.run("ALTER TABLE \(name) RENAME TO next_\(name)")
            }
            try createReviewTables(in: db, sampleOnly: true)
            try db.run(
                """
                INSERT INTO study_questions SELECT id,page,item_key,revision,rule,x,y,width,height,
                    excerpt,question,answer,decision FROM next_study_questions
                """)
            try db.run("INSERT INTO review_cards SELECT * FROM next_review_cards")
            try db.run("INSERT INTO review_events SELECT * FROM next_review_events")
            for name in ["review_events", "review_cards", "study_questions"] {
                try db.run("DROP TABLE next_\(name)")
            }
            try db.run("PRAGMA user_version=3")
        }
    }
}
