import Foundation

/// Only these fixed identifiers are interpolated into SQL. Versions are always bound as values.
enum AnalysisQueue: Sendable, Equatable {
    case sample
    case handwriting(String)
    case learning(String)
    case outline(String, handwriting: String?)

    var jobs: String {
        switch self {
        case .sample: "analysis_jobs"
        case .handwriting: "handwriting_jobs"
        case .learning: "learning_jobs"
        case .outline: "outline_jobs"
        }
    }

    var pages: String {
        switch self {
        case .sample: "active_samples"
        case .handwriting: "active_handwriting"
        case .learning: "active_learning"
        case .outline: "active_outline"
        }
    }

    var rule: SQLValue {
        switch self {
        case .sample: .integer(LocalSample.version)
        case .handwriting(let version), .learning(let version), .outline(let version, _): .text(version)
        }
    }

    // Never recognize ink twice. The same condition gates claiming and timer selection
    // so failed or delayed recognition cannot create a busy loop.
    var dependency: (sql: String, bindings: [SQLValue]) {
        guard case .outline(_, let handwriting) = self else { return ("", []) }
        guard let handwriting else {
            return ("AND EXISTS(SELECT 1 FROM pdf_pages f WHERE f.page=j.page)", [])
        }
        return ("""
            AND (j.revision=0 OR EXISTS(
                SELECT 1 FROM handwriting_jobs h WHERE h.page=j.page AND h.revision=j.revision
                AND h.rule=? AND h.state='completed'))
            """, [.text(handwriting)])
    }
}

/// Limit discovery to the edited page during continuous writing. Opening search includes older pages.
enum Discovery: Sendable, Hashable {
    case all
    case resume
    case enrolled
    case page(Int64)
    case notebook(Int64)
}

struct AnalysisJob: Sendable {
    let pageID: Int64
    let notebookID: Int64
    let revision: Int64
    let queue: AnalysisQueue
    let lease: String
    let attempt: Int
    let drawing: Data
    let original: Data
    let pdfIndex: Int?
}

enum QueueStep: Sendable {
    case run(AnalysisJob)
    case wait(until: Date)
    case idle
}

extension CanvasStore {
    static let attemptLimit = 3
    static let leaseDuration: TimeInterval = 15

    private func reconcile(
        _ queue: AnalysisQueue, discovery: Discovery, ready: Date, in db: Connection
    ) throws {
        var filter: String
        var bindings: [SQLValue] = [queue.rule, .date(ready), queue.rule]
        switch discovery {
        case .all: filter = ""
        case .page(let id):
            filter = "AND a.page = ?"
            bindings.append(.integer(id))
        case .notebook(let id):
            filter = "AND a.notebook = ?"
            bindings.append(.integer(id))
        case .enrolled: filter = "AND a.page IN (SELECT page FROM learning_pages)"
        case .resume:
            // A kill before the first wakeup can leave the last open page without a job.
            filter = """
                AND a.page IN (SELECT page FROM \(queue.jobs) UNION
                    SELECT last_page FROM (SELECT last_page FROM notebooks WHERE archived = 0
                                           ORDER BY opened DESC, id DESC LIMIT 1))
                """
        }
        if case .outline(_, nil) = queue {
            filter += " AND EXISTS(SELECT 1 FROM pdf_pages f WHERE f.page=a.page)"
        }
        try db.run(
            """
            INSERT INTO \(queue.jobs)(page, revision, rule, state, ready)
            SELECT a.page, a.revision, ?, 'pending', ? FROM \(queue.pages) a
            LEFT JOIN \(queue.jobs) old ON old.page = a.page
            WHERE (old.page IS NULL OR a.revision != old.revision OR old.rule != ?) \(filter)
            ON CONFLICT(page) DO UPDATE SET
                revision = excluded.revision, rule = excluded.rule, state = 'pending',
                attempts = 0, ready = excluded.ready, lease = NULL, lease_until = NULL,
                message = NULL, matches = 0
            """, bindings)
    }

    /// Wakeups are advisory. Revision comparison also fills any gap after a killed app or lost wakeup.
    func nextAnalysis(
        at now: Date, settle: TimeInterval, queue: AnalysisQueue = .sample, discovery: Set<Discovery> = [.all]
    ) throws -> QueueStep {
        try database().transaction { db in
            for scope in discovery.contains(.all) ? [.all] : discovery {
                try reconcile(queue, discovery: scope, ready: now.addingTimeInterval(settle), in: db)
            }
            try db.run(
                """
                UPDATE \(queue.jobs) SET
                    state = CASE WHEN attempts >= ? THEN 'failed' ELSE 'pending' END,
                    ready = ?, lease = NULL, lease_until = NULL, message = '上次处理被中断'
                WHERE state = 'running' AND lease_until <= ?
                """, [.integer(Int64(Self.attemptLimit)), .date(now), .date(now)])

            let token = UUID().uuidString
            let original =
                queue == .sample ? "(SELECT original FROM sample_pages WHERE page = j.page)" : "NULL"
            let drawing: String
            if case .outline = queue { drawing = "NULL" } else { drawing = "p.drawing" }
            let dependency = queue.dependency
            let jobs = try db.query(
                """
                SELECT j.page, j.revision, j.attempts, \(drawing), \(original),
                       (SELECT position FROM pdf_pages WHERE page = j.page),p.notebook
                FROM \(queue.jobs) j JOIN \(queue.pages) a ON a.page = j.page AND a.revision = j.revision
                    JOIN pages p ON p.id = j.page
                WHERE j.state = 'pending' AND j.ready <= ? AND j.rule = ? \(dependency.sql)
                ORDER BY a.opened DESC, j.ready, j.page LIMIT 1
                """, [.date(now), queue.rule] + dependency.bindings
            ) { stmt in
                let row = SQLRow(stmt)
                return AnalysisJob(
                    pageID: row.integer(0), notebookID: row.integer(6), revision: row.integer(1), queue: queue,
                    lease: token, attempt: Int(row.integer(2)) + 1,
                    drawing: row.data(3), original: row.data(4),
                    pdfIndex: row.isNull(5) ? nil : Int(row.integer(5)))
            }

            if let next = jobs.first {
                try db.run(
                    """
                    UPDATE \(queue.jobs) SET state = 'running', attempts = attempts + 1,
                        lease = ?, lease_until = ?, message = NULL WHERE page = ?
                    """,
                    [.text(token), .date(now.addingTimeInterval(Self.leaseDuration)), .integer(next.pageID)],
                    requireChange: true)
                return .run(next)
            }
            let wake = try db.query(
                """
                SELECT CASE j.state WHEN 'running' THEN j.lease_until ELSE j.ready END AS wake
                FROM \(queue.jobs) j JOIN \(queue.pages) a ON a.page = j.page
                WHERE j.state IN ('pending','running') AND j.revision = a.revision AND j.rule = ? \(dependency.sql)
                ORDER BY wake LIMIT 1
                """, [queue.rule] + dependency.bindings
            ) { SQLRow($0).date(0) }
            if let deadline = wake.first { return .wait(until: deadline) }
            return .idle
        }
    }

    /// Lease validation and writes share an IMMEDIATE transaction so even another connection cannot race them.
    func owns(_ job: AnalysisJob, in db: Connection, at now: Date) throws -> Bool {
        let queue = job.queue
        return try !db.query(
            """
            SELECT 1 FROM \(queue.jobs) j JOIN \(queue.pages) a ON j.page = a.page AND a.revision = j.revision
            WHERE j.page = ? AND j.revision = ? AND j.rule = ? AND j.state = 'running'
                  AND j.lease = ? AND j.lease_until > ?
            """,
            [
                .integer(job.pageID), .integer(job.revision), queue.rule,
                .text(job.lease), .date(now),
            ]
        ) { _ in true }.isEmpty
    }

    @discardableResult
    func finish(_ job: AnalysisJob, drafts: [QuestionDraft], at now: Date) throws -> Bool {
        try database().transaction { db in
            guard job.queue == .sample, try owns(job, in: db, at: now) else { return false }
            for draft in drafts {
                let box = draft.region
                // An unchanged sample can move to the current revision, keeping its decision and history.
                try db.run(
                    """
                    INSERT INTO study_questions
                        (page, item_key, revision, rule, x, y, width, height, excerpt, question, answer)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(page, item_key) DO UPDATE SET
                        revision = excluded.revision, rule = excluded.rule,
                        x = excluded.x, y = excluded.y, width = excluded.width, height = excluded.height
                    WHERE study_questions.excerpt = excluded.excerpt AND study_questions.question = excluded.question
                          AND study_questions.answer = excluded.answer
                    """,
                    [
                        .integer(job.pageID), .text(draft.key), .integer(job.revision), job.queue.rule,
                        .real(box.x), .real(box.y), .real(box.width), .real(box.height),
                        .text(draft.excerpt), .text(draft.question), .text(draft.answer),
                    ])
            }
            // The read path already hides stale proposals during processing. Retire only unanswered ones.
            try db.run(
                """
                DELETE FROM study_questions
                WHERE page = ? AND decision = 'proposed' AND (revision != ? OR rule != ?)
                """, [.integer(job.pageID), .integer(job.revision), job.queue.rule])
            try db.run(
                """
                UPDATE analysis_jobs SET state = 'completed', lease = NULL, lease_until = NULL, matches = ?
                WHERE page = ?
                """, [.integer(Int64(drafts.count)), .integer(job.pageID)], requireChange: true)
            return true
        }
    }

    @discardableResult
    func fail(_ job: AnalysisJob, message: String, at now: Date) throws -> Bool {
        try database().transaction { db in
            guard try owns(job, in: db, at: now) else { return false }
            let retry = job.attempt < Self.attemptLimit
            let next = now.addingTimeInterval(job.attempt == 1 ? 1 : 4)
            try db.run(
                """
                UPDATE \(job.queue.jobs) SET state = ?, ready = ?, lease = NULL, lease_until = NULL, message = ?
                WHERE page = ?
                """,
                [.text(retry ? "pending" : "failed"), .date(next), .text(message), .integer(job.pageID)],
                requireChange: true)
            return true
        }
    }

    public func retryAnalysis(pageID: Int64) throws {
        let db = try database()
        let sample = try !db.query("SELECT 1 FROM sample_pages WHERE page = ?", [.integer(pageID)]) { _ in
            true
        }.isEmpty
        let queue: AnalysisQueue = sample ? .sample : .learning("")
        try db.run(
            """
            UPDATE \(queue.jobs) SET state = 'pending', attempts = 0, ready = ?, message = NULL
            WHERE page = ? AND (state = 'failed' OR (state='completed' AND message IS NOT NULL))
              AND page IN (SELECT page FROM \(queue.pages))
            """, [.date(.now), .integer(pageID)], requireChange: true)
    }
}
