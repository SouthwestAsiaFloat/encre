import Foundation

public struct StudyCoverage: Sendable, Equatable {
    public struct Goal: Sendable, Equatable, Identifiable {
        public let id, paper: Int64
        public let kind, claim, goal: String
        public let question: Int64?
        public let sources: [HandwritingMatch]
        public let demand: StudyDemand?
        public var expectation: String {
            guard let demand else { return goal }
            let scope = demand.condition.isEmpty ? "" : "（" + demand.condition + "）"
            return demand.mode.label + scope + " · " + demand.required.joined(separator:"、")
        }
    }
    public let goals: [Goal]
    public let pending, uncertain, skipped, examples, waiting: Int
    public let latest: Int64?
    public struct FollowUp: Sendable, Equatable {
        public let reason: String
        public let count: Int
    }
    public let followUps: [FollowUp]
}

struct StudySlice: Sendable {
    struct Source: Sendable {
        let id, page, revision: Int64
        let evidence: Evidence
        let status: String
    }
    let book: Int64
    let ticket: String
    var sources: [Source]
    var lines: [StudyLine]
    var visual: [Int: Fragment] = [:]
    var unresolved: Set<Int> = []
    var languages: [Int64:String] = [:]
    var hints: [StudyContext] = []
    var languageSnapshot: ChapterSnapshot?
    let paper: Int64?
    let prior: [String]
    let withdrawn: Set<String>
    var hasMore = false
    var blocked = Set<Int>()
    var shared: [Int: [Int]] = [:]
    var retry = false
    var round = 0
    var priorDraft: [Concept] = []
    var reading: PageReading?

    func source(_ ref: Int) -> Source { sources[ref - 1] }
}

extension CanvasStore {
    func migrateVisualSources(in db: Connection) throws {
        let fields = try db.query("PRAGMA table_info(goal_sources)") { SQLRow($0).text(1) }
        if !fields.contains("visual") { try db.run("ALTER TABLE goal_sources ADD COLUMN visual BLOB") }
        let local = try db.query("SELECT id,evidence FROM study_segments WHERE status='local'") {
            (SQLRow($0).integer(0), try JSONDecoder().decode(Evidence.self, from: SQLRow($0).data(1)))
        }
        for (id, evidence) in local where evidence.focus.text.isEmpty && evidence.note == nil {
            try db.run("UPDATE study_segments SET status='ink' WHERE id=?", [.integer(id)])
        }
        try db.run("PRAGMA user_version=10")
    }

    func migrateCoverage(in db: Connection) throws {
        for sql in [
            """
            CREATE TABLE IF NOT EXISTS study_segments(
              id INTEGER PRIMARY KEY AUTOINCREMENT, page INTEGER NOT NULL REFERENCES pages(id),
              revision INTEGER NOT NULL, position INTEGER NOT NULL, evidence BLOB NOT NULL, status TEXT NOT NULL)
            """,
            "CREATE INDEX IF NOT EXISTS segments_by_page ON study_segments(page,position)",
            """
            CREATE TABLE IF NOT EXISTS study_papers(
              id INTEGER PRIMARY KEY, notebook INTEGER NOT NULL REFERENCES notebooks(id),
              created REAL NOT NULL UNIQUE, closed INTEGER NOT NULL DEFAULT 0)
            """,
            """
            CREATE TABLE IF NOT EXISTS study_goals(
              id INTEGER PRIMARY KEY, paper INTEGER NOT NULL REFERENCES study_papers(id),
              method TEXT NOT NULL, kind TEXT NOT NULL, claim TEXT NOT NULL, goal TEXT NOT NULL,
              question INTEGER REFERENCES study_questions(id))
            """,
            """
            CREATE TABLE IF NOT EXISTS goal_sources(
              goal INTEGER NOT NULL REFERENCES study_goals(id) ON DELETE CASCADE,
              segment INTEGER NOT NULL REFERENCES study_segments(id), PRIMARY KEY(goal,segment))
            """,
            "CREATE INDEX IF NOT EXISTS goals_by_segment ON goal_sources(segment)",
            "CREATE INDEX IF NOT EXISTS goals_by_question ON study_goals(question)",
            """
            CREATE TABLE IF NOT EXISTS paper_cards(
              question INTEGER PRIMARY KEY REFERENCES study_questions(id),
              paper INTEGER NOT NULL REFERENCES study_papers(id), exercise BLOB NOT NULL)
            """,
            """
            CREATE TABLE IF NOT EXISTS segment_fallbacks(
              segment INTEGER NOT NULL REFERENCES study_segments(id) ON DELETE CASCADE,
              question INTEGER NOT NULL, PRIMARY KEY(segment,question))
            """,
            """
            CREATE TABLE IF NOT EXISTS study_runs(
              notebook INTEGER PRIMARY KEY REFERENCES notebooks(id), ticket TEXT NOT NULL)
            """,
            """
            CREATE VIEW IF NOT EXISTS current_paper_cards AS
            SELECT c.question,p.created,c.paper,c.exercise FROM paper_cards c JOIN study_papers p ON p.id=c.paper
            WHERE EXISTS(SELECT 1 FROM study_goals g WHERE g.question=c.question)
              AND NOT EXISTS(SELECT 1 FROM study_goals g JOIN goal_sources l ON l.goal=g.id
                JOIN study_segments s ON s.id=l.segment JOIN pages a ON a.id=s.page
                WHERE g.question=c.question AND s.revision!=a.revision)
            """,
            """
            CREATE VIEW IF NOT EXISTS replaced_fallbacks AS
            SELECT DISTINCT f.question FROM segment_fallbacks f JOIN goal_sources l ON l.segment=f.segment
              JOIN study_goals g ON g.id=l.goal JOIN current_paper_cards c ON c.question=g.question
              JOIN review_cards r ON r.question=f.question WHERE r.reviews=0 AND r.archived=0
            """,
        ] { try db.run(sql) }
        // Import reviewed and empty decisions separately. No queue reset or inference during migration.
        let pages = try db.query("""
            SELECT j.page,j.revision,j.lesson FROM learning_jobs j JOIN active_learning a
            ON a.page=j.page AND a.revision=j.revision WHERE j.state='completed' AND j.lesson IS NOT NULL
              AND NOT EXISTS(SELECT 1 FROM pdf_pages f WHERE f.page=j.page)
            """) { (SQLRow($0).integer(0), SQLRow($0).integer(1), SQLRow($0).data(2)) }
        for (page, revision, data) in pages {
            guard let memory = try? JSONDecoder().decode(LessonMemory.self, from: data), memory.revision == revision else { continue }
            try syncSegments(memory.analyzed + memory.deferred, page: page, revision: revision, facts: memory.facts, in: db)
        }
        try db.run("PRAGMA user_version=9")
    }

    func invalidateRun(page: Int64, in db: Connection) throws {
        try db.run("DELETE FROM study_runs WHERE notebook=(SELECT notebook FROM pages WHERE id=?)", [.integer(page)])
    }

    /// Match unchanged fragments on a revised page before retiring any dependencies.
    func syncSegments(_ inputs: [Evidence], page: Int64, revision: Int64, facts: [NoteFact], in db: Connection) throws {
        try invalidateRun(page: page, in: db)
        let visualIDs = Set(try db.query("SELECT l.segment FROM goal_sources l JOIN study_segments s ON s.id=l.segment WHERE s.page=? AND l.visual IS NOT NULL", [.integer(page)]) { SQLRow($0).integer(0) })
        var previous = try db.query("SELECT id,evidence,revision FROM study_segments WHERE page=?", [.integer(page)]) {
            (SQLRow($0).integer(0), try JSONDecoder().decode(Evidence.self, from: SQLRow($0).data(1)), SQLRow($0).integer(2))
        }
        let local = try db.query("""
            SELECT s.question,s.proof,c.reviews,c.archived FROM point_sources s
            JOIN review_cards c ON c.question=s.question WHERE s.page=? AND s.revision=?
            """, [.integer(page), .integer(revision)]) { stmt in
                let row = SQLRow(stmt)
                return (id: row.integer(0), fact: try JSONDecoder().decode(NoteFact.self, from: row.data(1)),
                        protected: row.integer(2) > 0 || row.integer(3) > 0)
            }
        let reserved = try priorEvidence(page: page, protectedOnly: true, in: db).values
        for (index, e) in inputs.enumerated() {
            var plain = e
            plain.trace = nil
            guard !reserved.contains(plain) else { continue }
            let values: [SQLValue] = [.integer(revision), .integer(Int64(index))]
            if let i = previous.firstIndex(where: { id, old, rev in
                if old == e { return rev == revision || e.trace != nil || !visualIDs.contains(id) }
                return old.trace == nil && old == plain && !visualIDs.contains(id)
            }) {
                let id = previous.remove(at: i).0
                try db.run("UPDATE study_segments SET revision=?,position=?,evidence=? WHERE id=?", values + [.blob(try JSONEncoder().encode(e)), .integer(id)])
                continue
            }
            let blocked = e.focus.text.isEmpty || LessonBatch.unsafe(e.focus.text)
                || e.note.map { LessonBatch.unsafe($0.text) } == true
                || e.focus.text.utf8.count + (e.note?.text.utf8.count ?? 0) > 1800
            let matches = local.filter { $0.fact.evidence.focus == e.focus || $0.fact.evidence.note == e.focus }
            let existing = matches.contains { $0.protected || $0.fact.method != .pairing }
                || (matches.isEmpty && facts.contains { $0.evidence.focus == e.focus || $0.evidence.note == e.focus })
            let status = e.focus.text.isEmpty && e.note == nil ? "ink" : blocked ? "local" : existing ? "existing" : "new"
            try db.run("INSERT INTO study_segments(revision,position,page,evidence,status) VALUES(?,?,?,?,?)",
                       values + [.integer(page), .blob(try JSONEncoder().encode(e)), .text(status)])
            let segment = db.insertedID
            for match in matches where !existing {
                try db.run("INSERT INTO segment_fallbacks VALUES(?,?)", [.integer(segment), .integer(match.id)])
            }
        }
        for (id, _, _) in previous {
            // A combined exercise depends on every participating goal, including secondary pages.
            let dependencies = try db.query("""
                SELECT g.id FROM study_goals g WHERE g.id IN (SELECT goal FROM goal_sources WHERE segment=?)
                  OR g.question IN (SELECT j.question FROM study_goals j JOIN goal_sources l ON l.goal=j.id WHERE l.segment=?)
                """, [.integer(id), .integer(id)]) { SQLRow($0).integer(0) }
            for goal in dependencies {
                try db.run("""
                    UPDATE study_segments SET status='new' WHERE id IN (SELECT segment FROM goal_sources WHERE goal=?)
                    """, [.integer(goal)])
                try db.run("DELETE FROM study_goals WHERE id=?", [.integer(goal)])
            }
            try db.run("DELETE FROM study_segments WHERE id=?", [.integer(id)])
        }
        try db.run("""
            UPDATE study_questions SET revision=? WHERE page=? AND id IN (SELECT question FROM study_goals WHERE question IS NOT NULL)
            """, [.integer(revision), .integer(page)])
    }

    /// Preserve an explicit choice even if the learner acts while a remote request is in flight.
    func protect(_ question: Int64, in db: Connection) throws {
        let pages = try db.query("SELECT page FROM study_questions WHERE id=?", [.integer(question)]) { SQLRow($0).integer(0) }
        for page in pages { try invalidateRun(page: page, in: db) }
        try db.run("""
            UPDATE study_segments SET status='existing' WHERE status IN ('new','gap')
              AND id IN (SELECT segment FROM segment_fallbacks WHERE question=?)
            """, [.integer(question)])
    }

    func checkRun(_ slice: StudySlice, in db: Connection? = nil) throws {
        try Task.checkCancellation()
        if let snapshot = slice.languageSnapshot, try !snapshot.isCurrent(book:slice.book, in:db ?? database()) {
            throw StudyError.outdated
        }
        guard try (db ?? database()).query("""
            SELECT 1 FROM study_runs r JOIN notebooks n ON n.id=r.notebook
              WHERE n.archived=0 AND r.notebook=? AND r.ticket=?
            """, [.integer(slice.book), .text(slice.ticket)], map: { _ in true }).first == true
        else { throw StudyError.outdated }
    }

    private func waiting(_ book: Int64, in db: Connection) throws -> Int {
        try db.query("""
            SELECT count(*) FROM active_learning a LEFT JOIN learning_jobs j ON a.page=j.page
            WHERE a.notebook=? AND NOT EXISTS(SELECT 1 FROM pdf_pages f WHERE f.page=a.page)
              AND (j.page IS NULL OR j.revision!=a.revision OR j.state!='completed')
            """, [.integer(book)]) { Int(SQLRow($0).integer(0)) }.first ?? 0
    }

    func nextSlice(in book: Int64, excluding visited: Set<Int64>, small: Bool, visual: Bool = false, structured: Bool = false) throws -> StudySlice? {
        try database().transaction { db in
            guard try waiting(book, in: db) == 0 else { throw StudyError.notReady }
            let key = [SQLValue.integer(book)]
            let all = try db.query("""
                SELECT s.id,s.page,s.revision,s.status,COALESCE(p.attempts,0)
                FROM study_segments s JOIN study_pages a ON a.page=s.page
                LEFT JOIN study_progress p ON p.segment=s.id
                WHERE a.notebook=? AND a.revision=s.revision AND s.status!='local' AND (?=1 OR s.status NOT IN ('ink','inkGap')) ORDER BY a.page_number,s.position
                """, key + [.integer(visual ? 1 : 0)]) { stmt in
                    let row = SQLRow(stmt)
                    return (id: row.integer(0), page: row.integer(1), revision: row.integer(2), status: row.text(3), attempts: Int(row.integer(4)))
                }
            var pending = all.indices.filter {
                let item = all[$0]
                return !visited.contains(item.id) && (["new","gap","ink","inkGap"].contains(item.status)
                    || (structured && item.status == "unsure"))
            }
            let capacity = small ? 7 : 20
            if structured {
                // Process fresh regions before old failures. Never interleave two dense pages.
                let fresh = pending.filter { ["new","ink"].contains(all[$0].status) }
                if !fresh.isEmpty {
                    pending = fresh
                } else if let start = pending.min(by: { all[$0].attempts < all[$1].attempts }) {
                    // Rotate to the least attempted sources across foreground grants.
                    // Preserve spatial order near the selected source instead of interleaving rows.
                    pending.removeAll { $0 < start }
                }
                if let head = pending.first, all.lazy.filter({ $0.page == all[head].page }).prefix(9).count > 8 {
                    pending = pending.filter { all[$0].page == all[head].page }
                }
            }
            // A capped foreground grant must not retry the same prefix forever.
            // Preserve continuity within each window, with space for a preceding dependency.
            if pending.count > capacity, let next = pending.firstIndex(where: {
                all[$0].status == "new" || all[$0].status == "ink"
            }), next >= capacity / 2 {
                pending.removeFirst(next - 1)
            }
            guard let first = pending.first else { return nil }
            let ticket = UUID().uuidString
            try db.run("INSERT OR REPLACE INTO study_runs VALUES(?,?)", key + [.text(ticket)])
            var fragments = [Int: Evidence]()
            var bytes = 0
            func include(_ i: Int) throws -> Bool {
                let data = try db.query("SELECT evidence FROM study_segments WHERE id=?", [.integer(all[i].id)]) {
                    SQLRow($0).data(0)
                }
                guard let value = data.first else { return false }
                let e = try JSONDecoder().decode(Evidence.self, from: value)
                let n = e.focus.text.utf8.count + (e.note?.text.utf8.count ?? 0)
                guard bytes + n <= (small ? 2000 : 4800) else { return false }
                fragments[i] = e
                bytes += n
                return true
            }
            for i in pending.prefix(capacity) {
                if try !include(i) { break }
            }
            // Prefer whitespace near the natural end of a window. A row split
            // into several OCR boxes or a tall delimiter must not set the scale.
            if visual, fragments.count == capacity, pending.count > capacity,
               all[pending[capacity]].page == all[pending[capacity - 1]].page {
                let positions = pending.prefix(capacity).compactMap { fragments[$0]?.area }
                let median = positions.map(\.height).sorted()[capacity / 2]
                let probe = pending[capacity]
                let end = try db.query("SELECT evidence FROM study_segments WHERE id=?", [.integer(all[probe].id)]) {
                    try JSONDecoder().decode(Evidence.self, from: SQLRow($0).data(0)).area
                }.first
                if let end, median > 0 {
                    let boxes = positions + [end]
                    var cut = capacity
                    var best = 0.0
                    for i in (capacity * 2 / 3)...capacity {
                        let space = min(2, (boxes[i].y - boxes[i - 1].y) / median)
                        let score = space - Double(capacity - i) / Double(capacity)
                        if all[pending[i]].page == all[pending[i - 1]].page && score > best {
                            cut = i
                            best = score
                        }
                    }
                    for i in cut..<capacity { fragments[pending[i]] = nil }
                }
            }
            let targets = Set(fragments.keys)
            guard let last = targets.max() else { throw StudyError.notReady }
            let reserve = structured && Set(targets.map { all[$0].page }).count == 1
                && all.lazy.filter { $0.page == all[first].page }.prefix(9).count > 8
            for i in reserve ? [] : [first - 1, last + 1, first - 2] where all.indices.contains(i) && fragments.count < targets.count + 2 {
                guard ["unsure","done","examples","existing"].contains(all[i].status) else { continue }
                _ = try include(i)
            }
            var lines = [StudyLine](), sources = [StudySlice.Source]()
            var page = 0
            var order = fragments.keys.sorted()
            if visual && targets.count > 8 {
                // Stabilize reading order against small baseline jitter. Anchor
                // each row once instead of using a non-transitive fuzzy sort.
                var start = 0
                while start < order.count {
                    let i = order[start]
                    guard let anchor = fragments[i]?.area else { break }
                    var end = start + 1
                    while end < order.count, all[order[end]].page == all[i].page,
                          let next = fragments[order[end]]?.area,
                          abs(next.midY - anchor.midY) <= min(anchor.height, next.height) * 0.55 {
                        end += 1
                    }
                    order[start..<end].sort { (fragments[$0]?.area.x ?? 0) < (fragments[$1]?.area.x ?? 0) }
                    start = end
                }
            }
            for i in order {
                let a = all[i]
                guard let e = fragments[i] else { continue }
                if sources.last?.page != a.page { page += 1 }
                sources.append(.init(id: a.id, page: a.page, revision: a.revision, evidence: e, status: a.status))
                lines.append(StudyLine(id: sources.count, page: page,
                                       text: [e.focus.text, e.note?.text].compactMap { $0 }.joined(separator: " ｜ "),
                                       context: !targets.contains(i)))
            }
            let paper = try db.query("SELECT id FROM study_papers WHERE notebook=? AND closed=0", key) {
                SQLRow($0).integer(0)
            }.first
            let prior = try db.query("""
                SELECT g.claim,g.demand FROM study_goals g JOIN study_papers p ON p.id=g.paper WHERE p.notebook=? AND g.question IS NOT NULL
                """, key) {
                    let r = SQLRow($0)
                    return Concept.key(r.text(0),try r.demand(1))
                }
            let withdrawn = try db.query("""
                SELECT q.question FROM study_questions q JOIN paper_cards c ON c.question=q.id
                JOIN study_papers p ON p.id=c.paper WHERE p.notebook=? AND (q.decision='dismissed' OR q.id IN (SELECT question FROM current_paper_cards))
                """, key) { Exercise.fold(SQLRow($0).text(0)) }
            var slice = StudySlice(book: book, ticket: ticket, sources: sources, lines: lines, paper: paper,
                              prior: prior, withdrawn: Set(withdrawn), hasMore: pending.count > targets.count)
            if structured {
                slice.round = targets.map { all[$0].attempts }.min() ?? 0
            }
            return slice
        }
    }

    /// A learner can dispute a generated question without recording a grade.
    /// Keep the original row and events for history. Reopen the evidence locally,
    /// never forwarding the disputed answer or the learner's decision to a provider.
    public func withdrawExercise(_ card: ReviewCard) throws {
        guard let paper = card.item.paperID, !card.archived else { throw StudyError.outdated }
        let book = SQLValue.integer(card.item.source.notebookID)
        let id = SQLValue.integer(card.id)
        try database().transaction { db in
            let valid = try db.query("""
                SELECT 1 FROM current_paper_cards c JOIN review_cards r ON r.question=c.question
                JOIN study_questions q ON q.id=c.question JOIN study_pages a ON a.page=q.page
                WHERE c.question=? AND c.paper=? AND a.notebook=? AND a.revision=? AND r.reviews=?
                  AND r.archived=0 AND q.decision='accepted'
                """, [id, .integer(paper), book, .integer(card.item.source.revision), .integer(Int64(card.reviewCount))]) { _ in true }
            guard valid.first == true else { throw StudyError.outdated }
            try db.run("DELETE FROM study_runs WHERE notebook=?", [book])
            let open = try db.query("SELECT id FROM study_papers WHERE notebook=? ORDER BY id DESC LIMIT 1", [book]) {
                SQLRow($0).integer(0)
            }
            guard let open = open.first else { throw StudyError.outdated }
            try db.run("UPDATE study_papers SET closed=0 WHERE id=?", [.integer(open)])
            try db.run("""
                UPDATE study_segments SET status='gap' WHERE id IN (
                    SELECT l.segment FROM goal_sources l JOIN study_goals g ON g.id=l.goal WHERE g.question=?)
                  AND status NOT IN ('existing','local')
                """, [id])
            try db.run("""
                DELETE FROM study_readings WHERE page IN (
                    SELECT s.page FROM goal_sources l JOIN study_goals g ON g.id=l.goal
                    JOIN study_segments s ON s.id=l.segment WHERE g.question=?)
                """,[id])
            try db.run("""
                DELETE FROM study_progress WHERE segment IN (
                  SELECT l.segment FROM goal_sources l JOIN study_goals g ON g.id=l.goal WHERE g.question=?)
                """,[id])
            try db.run("UPDATE study_goals SET question=NULL,paper=? WHERE question=?", [.integer(open), id], requireChange: true)
            try db.run("UPDATE review_cards SET archived=1 WHERE question=?", [id], requireChange: true)
            try db.run("UPDATE study_questions SET decision='dismissed' WHERE id=?", [id], requireChange: true)
        }
    }

    /// Commit even uncovered points. A transport failure or rejected exercise never consumes their sources.
    func publish(_ result: StudyResult, for slice: StudySlice, method: GenerationMethod) throws {
        try database().transaction { db in
            try checkRun(slice, in: db)
            try remember(result,for:slice,method:method,in:db)
            let paper: Int64
            if let open = slice.paper { paper = open }
            else {
                try db.run("INSERT INTO study_papers(notebook,created) VALUES(?,?)", [.integer(slice.book), .date(.now)])
                paper = db.insertedID
            }
            let targets = slice.lines.filter { !$0.context }
            // A reinspection may omit a previously supported point, even on a line with
            // another accepted point. Only replace that outstanding goal if it was revisited.
            var retained = Set<Int64>()
            let pending = try db.query("""
                SELECT g.id,g.claim,g.goal,l.segment,g.demand FROM study_goals g JOIN goal_sources l ON l.goal=g.id
                WHERE g.paper=? AND g.question IS NULL
                """, [.integer(paper)]) {
                    let row = SQLRow($0)
                    return (id: row.integer(0), claim: row.text(1), goal: row.text(2), segment: row.integer(3), demand: try row.demand(4))
                }
            for (id, old) in Dictionary(grouping: pending, by: \.id) {
                let segments = Set(old.map(\.segment))
                guard let goal = old.first, targets.contains(where: { segments.contains(slice.source($0.id).id) }) else { continue }
                let revisited = result.points.contains { point in
                    let refs = Set(point.refs.map { slice.source($0).id })
                    if let demand = goal.demand {
                        // A different exercise on the same line must never consume this gap.
                        return segments == refs && point.demand?.identity == demand.identity
                    }
                    return !segments.isDisjoint(with: refs) &&
                        (NoteFact.normalize(point.claim) == NoteFact.normalize(goal.claim) ||
                         (segments == refs && NoteFact.normalize(point.goal) == NoteFact.normalize(goal.goal)))
                }
                if revisited {
                    try db.run("DELETE FROM study_goals WHERE id=?", [.integer(id)])
                } else {
                    retained.formUnion(segments)
                }
            }
            for line in targets {
                let id = slice.source(line.id).id
                var status = retained.contains(id) || slice.unresolved.contains(line.id) ? "gap" : result.status(line.id)
                if status == "unsure", slice.reading != nil { status = "gap" }
                if status == "gap" && slice.source(line.id).evidence.focus.text.isEmpty { status = "inkGap" }
                let reason: String
                switch status {
                case "done": reason = "已有练习"
                case "skip": reason = result.reasons[line.id] ?? "非学习内容或分隔标记"
                case "examples": reason = result.reasons[line.id] ?? "仅作示例"
                default:
                    if slice.unresolved.contains(line.id) { reason = "需要核对笔迹" }
                    else if slice.blocked.contains(line.id) { reason = "缺少关联依据" }
                    else if retained.contains(id) || result.points.contains(where: { $0.refs.contains(line.id) }) {
                        reason = "待补练习或核对答案"
                    } else { reason = "待确认内容和归属" }
                }
                try db.run("""
                    INSERT INTO study_progress(segment,attempts,reason) VALUES(?,1,?)
                    ON CONFLICT(segment) DO UPDATE SET attempts=study_progress.attempts+1,reason=excluded.reason
                    """,[.integer(id),.text(reason)])
                try db.run("UPDATE study_segments SET status=? WHERE id=?", [.text(status), .integer(id)])
            }
            var cards = [Int: Int64]()
            for card in result.cards {
                let refs = card.targets.flatMap { result.points[$0 - 1].refs }
                guard let primary = refs.first(where: { !slice.lines[$0 - 1].context }) else { throw StudyError.outdated }
                let src = slice.source(primary)
                let evidence = slice.visual[primary].map {
                    Evidence(origin: .handwriting, focus: $0, line: [], context: "图像核对", note: nil)
                } ?? src.evidence
                let box = evidence.focus.region
                try db.run("""
                    INSERT INTO study_questions(page,item_key,revision,rule,x,y,width,height,excerpt,question,answer,evidence,method,decision)
                    VALUES(?,?,?,9,?,?,?,?,?,?,?,?,?,'accepted')
                    """, [.integer(src.page), .text("paper/" + UUID().uuidString), .integer(src.revision),
                          .real(box.x), .real(box.y), .real(box.width), .real(box.height), .text(evidence.excerpt),
                          .text(card.prompt), .text(card.exercise.solution), .blob(try JSONEncoder().encode(evidence)), .text(method.rawValue)])
                let question = db.insertedID
                try db.run("INSERT INTO review_cards(question,due) VALUES(?,?)", [.integer(question), .date(.now)])
                try db.run("INSERT INTO paper_cards VALUES(?,?,?)",
                           [.integer(question), .integer(paper), .blob(try JSONEncoder().encode(card.exercise))])
                for target in card.targets { cards[target] = question }
            }
            for (i, point) in result.points.enumerated() {
                try db.run("INSERT INTO study_goals(paper,method,kind,claim,goal) VALUES(?,?,?,?,?)",
                           [.integer(paper), .text(method.rawValue), .text(point.kind), .text(point.claim), .text(point.goal)])
                let goal = SQLValue.integer(db.insertedID)
                if let demand = point.demand {
                    try db.run("UPDATE study_goals SET demand=? WHERE id=?",
                               [.blob(try JSONEncoder().encode(demand)),goal])
                }
                for ref in point.refs {
                    try db.run("INSERT INTO goal_sources(goal,segment) VALUES(?,?)", [goal, .integer(slice.source(ref).id)])
                    if let view = slice.visual[ref] {
                        try db.run("UPDATE goal_sources SET visual=? WHERE goal=? AND segment=?",
                                   [.blob(try JSONEncoder().encode(view)), goal, .integer(slice.source(ref).id)])
                    }
                }
                if let id = cards[i + 1] {
                    try db.run("UPDATE study_goals SET question=? WHERE id=?", [.integer(id), goal])
                }
            }
            try db.run("""
                UPDATE study_papers SET closed=1 WHERE id=? AND NOT EXISTS (
                  SELECT 1 FROM study_segments s JOIN pages a ON s.page=a.id WHERE a.notebook=? AND s.status IN ('gap','new','inkGap','ink'))
                """, [.integer(paper), .integer(slice.book)])
            try db.run("DELETE FROM study_runs WHERE ticket=?", [.text(slice.ticket)])
        }
    }

    func knowledge(in db: Connection, book: Int64? = nil) throws -> [StudyCoverage.Goal] {
        let rows = try db.query("""
            SELECT g.id,g.kind,g.claim,g.goal,g.question,s.id,s.evidence,a.notebook,a.title,a.page,a.page_number,a.revision,g.paper,l.visual,g.demand
            FROM study_goals g JOIN goal_sources l ON l.goal=g.id JOIN study_segments s ON s.id=l.segment
            JOIN study_pages a ON s.page=a.page AND s.revision=a.revision WHERE (?=0 OR a.notebook=?)
            AND NOT EXISTS (SELECT 1 FROM goal_sources b JOIN study_segments t ON t.id=b.segment
                JOIN pages p ON p.id=t.page WHERE b.goal=g.id AND t.revision!=p.revision)
            ORDER BY g.id,a.page_number,s.position
            """, [.integer(book ?? 0), .integer(book ?? 0)]) { stmt -> StudyCoverage.Goal in
                let r = SQLRow(stmt)
                let e = try JSONDecoder().decode(Evidence.self, from: r.data(6))
                let fragments = r.isNull(13) ? [e.focus, e.note].compactMap { $0 } :
                    [try JSONDecoder().decode(Fragment.self, from: r.data(13))]
                let sources = fragments.map { f in
                    HandwritingMatch(id: r.integer(5), source: SourceLocation(
                        notebookID: r.integer(7), notebookTitle: r.text(8), pageID: r.integer(9),
                        pageNumber: Int(r.integer(10)), revision: r.integer(11), currentRevision: r.integer(11),
                        region: f.region), text: r.isNull(13) ? f.text : "图像核对 · " + f.text)
                }
                return .init(id: r.integer(0), paper: r.integer(12), kind: r.text(1), claim: r.text(2), goal: r.text(3),
                             question: r.isNull(4) ? nil : r.integer(4), sources: sources, demand:try r.demand(14))
            }
        let groups = Dictionary(grouping: rows, by: \.id)
        return groups.keys.sorted().compactMap { key in
            guard let group = groups[key], let g = group.first else { return nil }
            return .init(id: key, paper: g.paper, kind: g.kind, claim: g.claim, goal: g.goal,
                         question: g.question, sources: group.flatMap(\.sources), demand:g.demand)
        }
    }

    public func coverage(in book: Int64) throws -> StudyCoverage {
        let db = try database()
        let counts = try db.query("""
            SELECT s.status,count(*) FROM study_segments s JOIN study_pages a ON a.page=s.page AND a.revision=s.revision
            WHERE a.notebook=? GROUP BY s.status
            """, [.integer(book)]) { (SQLRow($0).text(0), Int(SQLRow($0).integer(1))) }
        let n = Dictionary(uniqueKeysWithValues: counts)
        let latest = try db.query("SELECT id FROM study_papers WHERE notebook=? ORDER BY id DESC LIMIT 1",
                                  [.integer(book)]) { SQLRow($0).integer(0) }.first
        let followUps = try db.query("""
            SELECT COALESCE(p.reason,'待确认内容和归属'),COUNT(*) FROM study_segments s
            JOIN study_pages a ON s.page=a.page AND s.revision=a.revision
            LEFT JOIN study_progress p ON p.segment=s.id
            WHERE a.notebook=? AND s.status IN ('unsure','gap','inkGap')
            GROUP BY 1 ORDER BY 1
            """,[.integer(book)]) { row in
                StudyCoverage.FollowUp(reason:SQLRow(row).text(0),count:Int(SQLRow(row).integer(1)))
            }
        return try StudyCoverage(goals: knowledge(in: db, book: book), pending: n["new", default: 0] + n["gap", default: 0],
                                 uncertain: n["unsure", default: 0] + n["local", default: 0] + n["ink", default: 0] + n["inkGap", default: 0], skipped: n["skip", default: 0],
                                 examples: n["examples", default: 0], waiting: waiting(book, in: db), latest: latest, followUps: followUps)
    }
}


private extension SQLRow {
    func demand(_ index: Int32) throws -> StudyDemand? {
        isNull(index) ? nil : try JSONDecoder().decode(StudyDemand.self,from:data(index))
    }
}
