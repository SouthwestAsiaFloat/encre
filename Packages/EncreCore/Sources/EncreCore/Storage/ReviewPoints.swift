import Foundation

extension CanvasStore {
    func migrateReviewPoints(in db: Connection) throws {
        // A card belongs to a notebook fact. Its primary citation can move without moving its history.
        try db.run(
            """
            CREATE TABLE review_points(
                question INTEGER PRIMARY KEY REFERENCES study_questions(id),
                notebook INTEGER NOT NULL REFERENCES notebooks(id),
                topic TEXT NOT NULL, meaning TEXT NOT NULL, batch REAL NOT NULL,
                active INTEGER NOT NULL DEFAULT 0,
                UNIQUE(notebook,topic,meaning))
            """)
        try db.run(
            """
            CREATE TABLE point_sources(
                page INTEGER NOT NULL REFERENCES pages(id), revision INTEGER NOT NULL,
                question INTEGER NOT NULL REFERENCES review_points(question),
                proof BLOB NOT NULL, correction INTEGER NOT NULL,
                PRIMARY KEY(page,question))
            """)
        try db.run("CREATE INDEX point_by_question ON point_sources(question)")
        try db.run("PRAGMA user_version=6")
    }

    /// Reuse single-relation notes by their exact text, position and margin evidence. A
    /// multi-relation line may share a citation with another line, so parse those locally again.
    func priorPoints(page: Int64) throws -> [String: [NoteFact]] {
        let facts = try database().query(
            "SELECT proof FROM point_sources WHERE page=?", [.integer(page)]
        ) {
            try JSONDecoder().decode(NoteFact.self, from: SQLRow($0).data(0))
        }
        return Dictionary(
            grouping: facts.filter {
                $0.evidence.focus.text.rangeOfCharacter(from: CharacterSet(charactersIn: ";；\n")) == nil
            }, by: { $0.evidence.focus.text })
    }

    /// Expose the original, currently valid citations. A lone inactive row may be an
    /// erased question or a superseded answer and must not be presented as a conflict.
    func pausedSources(in db: Connection) throws -> [PausedSource] {
        try db.query(
            """
            WITH paused AS (
                SELECT r.notebook,r.topic FROM review_points r
                JOIN point_sources s ON s.question=r.question
                JOIN pages p ON p.id=s.page AND p.revision=s.revision
                GROUP BY r.notebook,r.topic
                HAVING MAX(r.active)=0 AND COUNT(DISTINCT r.question)>1
            )
            SELECT a.notebook,a.title,a.page,a.page_number,a.revision,s.proof,r.question
            FROM paused t JOIN review_points r ON r.notebook=t.notebook AND r.topic=t.topic
            JOIN point_sources s ON s.question=r.question
            JOIN study_pages a ON a.page=s.page AND a.revision=s.revision
            ORDER BY a.notebook,r.topic,a.page_number,r.question
            """
        ) { stmt in
            let row = SQLRow(stmt)
            let fact = try JSONDecoder().decode(NoteFact.self, from: row.data(5))
            let source = SourceLocation(
                notebookID: row.integer(0), notebookTitle: row.text(1), pageID: row.integer(2),
                pageNumber: Int(row.integer(3)), revision: row.integer(4), currentRevision: row.integer(4),
                region: fact.evidence.focus.region)
            return PausedSource(
                id: "\(row.integer(2))/\(row.integer(6))", cue: fact.cue, answer: fact.answer, source: source)
        }
    }

    /// Called only inside finishLearning after validating the lease and the saved revision.
    /// Reconsider only topics that had or now have evidence on this page.
    func mergePoints(_ facts: [NoteFact], job: AnalysisJob, at now: Date, in db: Connection) throws {
        let page = SQLValue.integer(job.pageID)
        let book = SQLValue.integer(job.notebookID)
        let revision = SQLValue.integer(job.revision)
        var affected = Set(
            try db.query(
                """
                SELECT r.topic FROM point_sources s JOIN review_points r ON r.question=s.question WHERE s.page=?
                """, [page]
            ) { SQLRow($0).text(0) })
        // A manual OCR retry or a language change can also replace evidence at the same revision.
        try db.run("DELETE FROM point_sources WHERE page=? AND revision=?", [page, revision])
        let encoder = JSONEncoder()
        for fact in facts {
            affected.insert(fact.topic)
            let key: [SQLValue] = [book, .text(fact.topic), .text(fact.meaning)]
            let existing = try db.query(
                """
                SELECT question FROM review_points WHERE notebook=? AND topic=? AND meaning=?
                """, key
            ) { SQLRow($0).integer(0) }.first
            let question: SQLValue
            if let existing {
                question = .integer(existing)
            } else {
                let e = fact.evidence
                let box = e.focus.region
                try db.run(
                    """
                    INSERT INTO study_questions(page,item_key,revision,rule,x,y,width,height,
                        excerpt,question,answer,evidence,method,decision)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,'accepted')
                    """,
                    [
                        page, .text("auto/" + UUID().uuidString), revision, job.queue.rule,
                        .real(box.x), .real(box.y), .real(box.width), .real(box.height),
                        .text(e.excerpt), .text(fact.prompt), .text(fact.displayedAnswer),
                        .blob(try encoder.encode(e)), .text(fact.method.rawValue),
                    ])
                question = .integer(db.insertedID)
                try db.run(
                    "INSERT INTO review_points(question,notebook,topic,meaning,batch) VALUES(?,?,?,?,?)",
                    [question] + key + [.date(now)])
                try db.run("INSERT INTO review_cards(question,due) VALUES(?,?)", [question, .date(now)])
            }
            try db.run(
                """
                INSERT INTO point_sources(page,revision,question,proof,correction) VALUES(?,?,?,?,?)
                ON CONFLICT(page,question) DO UPDATE SET revision=excluded.revision,
                    proof=excluded.proof,correction=excluded.correction
                WHERE point_sources.revision!=excluded.revision OR excluded.correction>point_sources.correction
                """,
                [
                    page, revision, question, .blob(try encoder.encode(fact)),
                    .integer(fact.correction ? 1 : 0),
                ])
        }
        try db.run("DELETE FROM point_sources WHERE page=? AND revision!=?", [page, revision])
        for topic in affected {
            try resolveTopic([book, .text(topic)], in: db)
        }
    }

    private func resolveTopic(_ key: [SQLValue], in db: Connection) throws {
        // Ambiguous answers pause together. An explicit correction outranks ordinary mentions.
        // Keep the primary source stable while valid, or fall back to another surviving citation.
        let rows = try db.query(
            """
            SELECT r.question,s.page,s.revision,s.proof,s.correction
            FROM review_points r JOIN point_sources s ON r.question=s.question
            JOIN pages p ON p.id=s.page AND p.revision=s.revision
            JOIN study_questions q ON q.id=r.question
            WHERE r.notebook=? AND r.topic=?
            ORDER BY s.correction DESC, (q.page=s.page) DESC, s.page
            """, key
        ) { stmt in
            let row = SQLRow(stmt)
            return (
                id: row.integer(0), page: row.integer(1), revision: row.integer(2),
                data: row.data(3), priority: row.integer(4)
            )
        }
        try db.run("UPDATE review_points SET active=0 WHERE notebook=? AND topic=? AND active=1", key)
        guard let best = rows.first,
            !rows.contains(where: { $0.priority == best.priority && $0.id != best.id })
        else { return }
        let fact = try JSONDecoder().decode(NoteFact.self, from: best.data)
        let box = fact.evidence.focus.region
        let id = SQLValue.integer(best.id)
        try db.run(
            """
            UPDATE study_questions SET page=?,revision=?,x=?,y=?,width=?,height=?,
                excerpt=?,question=?,answer=?,evidence=?,method=? WHERE id=?
            """,
            [
                .integer(best.page), .integer(best.revision), .real(box.x), .real(box.y),
                .real(box.width), .real(box.height), .text(fact.evidence.excerpt), .text(fact.prompt),
                .text(fact.displayedAnswer), .blob(try JSONEncoder().encode(fact.evidence)), .text(fact.method.rawValue), id,
            ], requireChange: true)
        try db.run("UPDATE review_points SET active=1 WHERE question=?", [id], requireChange: true)
    }
}
