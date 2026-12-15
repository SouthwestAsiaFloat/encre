import Foundation

extension CanvasStore {
    /// Current proposals follow the live page. Accepted questions survive a changed source for user review.
    public func studyOverview() throws -> StudyOverview {
        let db = try database()
        var analyses = try db.query(
            """
            SELECT a.notebook, a.title, a.page, a.revision, COALESCE(j.state, 'pending'),
                   COALESCE(j.attempts, 0), j.message, COALESCE(j.matches, 0)
            FROM active_samples a LEFT JOIN analysis_jobs j
                 ON a.page = j.page AND a.revision = j.revision AND j.rule = ?
            ORDER BY a.opened DESC, a.page_number
            """, [.integer(LocalSample.version)]
        ) { stmt in
            let row = SQLRow(stmt)
            guard let state = PageAnalysis.State(rawValue: row.text(4)) else { throw StorageError("任务状态无效") }
            return PageAnalysis(
                notebookID: row.integer(0), title: row.text(1), pageID: row.integer(2),
                revision: row.integer(3), state: state, attempts: Int(row.integer(5)),
                message: row.isNull(6) ? nil : row.text(6), matchCount: Int(row.integer(7)))
        }

        analyses += try db.query(
            """
            SELECT a.notebook,a.title,a.page,a.revision,
                   CASE WHEN j.revision=a.revision THEN j.state ELSE 'pending' END,
                   CASE WHEN j.revision=a.revision THEN j.attempts END,
                   CASE WHEN j.revision=a.revision THEN j.message END,
                   CASE WHEN j.revision=a.revision THEN j.matches END,a.page_number
            FROM learning_jobs j JOIN study_pages a ON a.page=j.page ORDER BY a.opened DESC,a.page_number
            """
        ) { stmt in
            let row = SQLRow(stmt)
            return PageAnalysis(
                notebookID: row.integer(0), title: "\(row.text(1)) · 第 \(row.integer(8)) 页",
                pageID: row.integer(2), revision: row.integer(3),
                state: PageAnalysis.State(rawValue: row.text(4)) ?? .pending,
                attempts: Int(row.integer(5)), message: row.isNull(6) ? nil : row.text(6),
                matchCount: Int(row.integer(7)), isSample: false)
        }
        let links = try linkedNotes(in: db)
        let objectives = Dictionary(grouping: try knowledge(in: db), by: \.question)
        let items: [(StudyQuestion, ReviewCard?)] = try db.query(
            """
            SELECT q.id, a.notebook, a.title, a.page, a.page_number, q.revision, a.revision,
                   q.x, q.y, q.width, q.height, q.excerpt, q.question, q.answer, q.decision,
                   c.reviews, c.due, c.archived, c.confirmed_revision,q.evidence,q.method,q.edits,COALESCE(pc.created,r.batch),s.proof,pc.paper,pc.exercise
            FROM study_questions q JOIN study_pages a ON a.page = q.page
                LEFT JOIN review_cards c ON q.id = c.question
                LEFT JOIN current_paper_cards pc ON q.id=pc.question
                LEFT JOIN review_points r ON q.id = r.question
                LEFT JOIN point_sources s ON s.question=q.id AND s.page=q.page AND s.revision=q.revision
            WHERE NOT EXISTS(SELECT 1 FROM replaced_fallbacks h WHERE h.question=q.id)
              AND (pc.question IS NOT NULL OR NOT EXISTS(SELECT 1 FROM paper_cards m WHERE m.question=q.id))
              AND (r.question IS NULL OR (r.active=1 AND q.revision=a.revision))
              AND (q.decision = 'accepted' OR (q.revision = a.revision AND (q.evidence IS NOT NULL OR q.rule = ?)))
            ORDER BY a.opened DESC, a.page_number, q.y, q.x
            """, [.integer(LocalSample.version)]
        ) { stmt in
            let row = SQLRow(stmt)
            guard
                let region = PageRegion(
                    x: row.real(7), y: row.real(8), width: row.real(9), height: row.real(10)),
                let decision = StudyQuestion.Decision(rawValue: row.text(14))
            else {
                throw StorageError("题目来源无效")
            }
            let source = SourceLocation(
                notebookID: row.integer(1), notebookTitle: row.text(2),
                pageID: row.integer(3), pageNumber: Int(row.integer(4)),
                revision: row.integer(5), currentRevision: row.integer(6), region: region)
            var question = StudyQuestion(
                id: row.integer(0), source: source, excerpt: row.text(11),
                question: row.text(12), answer: row.text(13), decision: decision)
            if !row.isNull(19) {
                question.evidence = try JSONDecoder().decode(Evidence.self, from: row.data(19))
                question.method = GenerationMethod(rawValue: row.text(20)) ?? .manual
                question.reference = links[question.id]
                question.editVersion = row.integer(21)
            }
            if !row.isNull(24) {
                question.paperID = row.integer(24)
                question.exercise = try JSONDecoder().decode(Exercise.self, from: row.data(25))
                let goals = objectives[question.id] ?? []
                question.objectives = goals.map(\.expectation)
                for citation in goals.flatMap(\.sources) {
                    if citation.source == source || (citation.source.pageID == source.pageID
                        && citation.source.region == question.evidence?.note?.region) { continue }
                    if !question.citations.contains(citation) { question.citations.append(citation) }
                }
            }
            if !row.isNull(23) {
                // Use the exact proof chosen by resolveTopic, including after an erasure on another page.
                let proof = try JSONDecoder().decode(NoteFact.self, from: row.data(23))
                if proof.prompt == question.question && proof.displayedAnswer == question.answer {
                    question.exercise = proof.exercise
                }
            }
            guard decision == .accepted else { return (question, nil) }
            guard !row.isNull(15) else { throw StorageError("复习卡片不完整") }
            let changed = !source.isCurrent && row.integer(18) != source.currentRevision
            return (
                question,
                ReviewCard(
                    item: question, reviewCount: Int(row.integer(15)), due: row.date(16),
                    archived: row.integer(17) != 0,
                    needsConfirmation: changed || question.reference?.source.isCurrent == false,
                    batch: row.isNull(22) ? nil : row.date(22))
            )
        }

        let history = try db.query(
            """
            SELECT e.id, e.card, q.question, e.grade, e.reviewed, e.due
            FROM review_events e JOIN study_questions q ON e.card = q.id
            ORDER BY e.reviewed DESC, e.rowid DESC LIMIT 50
            """
        ) { stmt in
            let row = SQLRow(stmt)
            guard let grade = ReviewGrade(rawValue: row.text(3)) else { throw StorageError("复习评分无效") }
            return ReviewEntry(
                id: row.text(0), cardID: row.integer(1), question: row.text(2),
                grade: grade, reviewedAt: row.date(4), nextDue: row.date(5))
        }

        return StudyOverview(
            analyses: analyses,
            suggestions: items.map(\.0).filter { $0.decision == .proposed },
            dismissed: items.map(\.0).filter { $0.decision == .dismissed },
            cards: items.compactMap(\.1).sorted { ($0.due, $0.id) < ($1.due, $1.id) },
            conflicts: try pausedSources(in: db),
            recentReviews: history)
    }

    /// A repeated accept retries the same logical operation. A competing dismiss cannot undo an acceptance.
    public func decide(_ question: StudyQuestion, as decision: StudyQuestion.Decision, at now: Date = .now)
        throws
    {
        try database().transaction { db in
            let previous = try db.query(
                """
                SELECT q.decision FROM study_questions q JOIN study_pages a
                    ON a.page = q.page AND a.revision = q.revision
                WHERE q.id = ? AND q.page = ? AND q.revision = ? AND (q.evidence IS NOT NULL OR q.rule = ?)
                    AND q.edits=? AND (q.method!='manual' OR ?!='accepted')
                    AND (?!='accepted' OR NOT EXISTS(
                        SELECT 1 FROM question_links r LEFT JOIN study_pages l ON r.page=l.page
                        WHERE r.question=q.id AND (l.page IS NULL OR r.revision!=l.revision)))
                """,
                [
                    .integer(question.id), .integer(question.source.pageID),
                    .integer(question.source.revision),
                    .integer(LocalSample.version), .integer(question.editVersion), .text(decision.rawValue),
                    .text(decision.rawValue),
                ]
            ) { SQLRow($0).text(0) }.first
            guard let previous else { throw StudyError.outdated }
            if previous == decision.rawValue { return }
            guard previous == question.decision.rawValue, question.decision != .accepted else {
                throw StudyError.outdated
            }
            try db.run(
                "UPDATE study_questions SET decision = ? WHERE id = ?",
                [.text(decision.rawValue), .integer(question.id)], requireChange: true)
            try invalidateRun(page: question.source.pageID, in: db)
            if decision == .accepted {
                try db.run(
                    "INSERT INTO review_cards(question, due) VALUES (?, ?)",
                    [.integer(question.id), .date(now)])
            }
        }
    }

    public func keepCard(_ card: ReviewCard) throws {
        try database().transaction { db in
            let id = SQLValue.integer(card.id)
            var removed = false
            if let link = card.item.reference, !link.source.isCurrent {
                try db.run(
                    """
                    DELETE FROM question_links WHERE question=? AND page=? AND revision=?
                    AND COALESCE((SELECT revision FROM study_pages a WHERE a.page=question_links.page),-1)=?
                    """,
                    [
                        id, .integer(link.source.pageID), .integer(link.source.revision),
                        .integer(link.source.currentRevision),
                    ], requireChange: true)
                removed = true
            }
            try db.run(
                """
                UPDATE review_cards SET confirmed_revision = ?
                WHERE question = ? AND archived = 0 AND EXISTS (
                    SELECT 1 FROM study_questions q JOIN study_pages a ON a.page = q.page
                    WHERE q.id = review_cards.question AND a.revision = ? AND (q.revision != a.revision OR ?)
                )
                """,
                [
                    .integer(card.item.source.currentRevision), id,
                    .integer(card.item.source.currentRevision),
                    .integer(removed ? 1 : 0),
                ], requireChange: true)
        }
    }

    public func setCardArchived(_ archived: Bool, cardID: Int64) throws {
        try database().transaction { db in
            try db.run("UPDATE review_cards SET archived = ? WHERE question = ?",
                       [.integer(archived ? 1 : 0), .integer(cardID)], requireChange: true)
            try protect(cardID, in: db)
        }
    }

    /// An event UUID deduplicates replays. The review count also protects against two distinct taps.
    @discardableResult
    public func rate(_ card: ReviewCard, grade: ReviewGrade, eventID: UUID, at now: Date = .now) throws
        -> Date
    {
        try database().transaction { db in
            let id = SQLValue.text(eventID.uuidString)
            let ordinal = Int64(card.reviewCount) + 1
            let replays = try db.query(
                """
                SELECT card, ordinal, grade, due FROM review_events WHERE id = ?
                """, [id]
            ) { stmt in
                let row = SQLRow(stmt)
                guard row.integer(0) == card.id, row.integer(1) == ordinal, row.text(2) == grade.rawValue
                else {
                    throw StudyError.conflictingEvent
                }
                return row.date(3)
            }
            if let due = replays.first { return due }

            // SQLite stores Unix seconds. Round through the same representation
            // before returning, so a first tap and an event replay agree exactly.
            let scheduled = now.addingTimeInterval(SampleSchedule.interval(for: grade))
            let due = Date(timeIntervalSince1970: scheduled.timeIntervalSince1970)
            try db.run(
                """
                UPDATE review_cards SET due = ?, reviews = reviews + 1
                WHERE question = ? AND reviews = ? AND archived = 0 AND due <= ?
                  AND NOT EXISTS (SELECT 1 FROM replaced_fallbacks f WHERE f.question=review_cards.question)
                  AND NOT EXISTS (SELECT 1 FROM question_links r LEFT JOIN study_pages l ON r.page=l.page
                      WHERE r.question=review_cards.question AND (l.page IS NULL OR r.revision!=l.revision))
                  AND EXISTS (SELECT 1 FROM study_questions q JOIN study_pages a ON a.page = q.page
                              WHERE q.id = review_cards.question AND a.revision = ? AND q.page = ?
                                AND NOT EXISTS(SELECT 1 FROM review_points r WHERE r.question=q.id AND r.active=0)
                                AND NOT EXISTS(SELECT 1 FROM paper_cards m WHERE m.question=q.id
                                    AND NOT EXISTS(SELECT 1 FROM current_paper_cards v WHERE v.question=q.id))
                                AND (q.revision = a.revision OR review_cards.confirmed_revision = a.revision))
                """,
                [
                    .date(due), .integer(card.id), .integer(ordinal - 1), .date(now),
                    .integer(card.item.source.currentRevision), .integer(card.item.source.pageID),
                ])
            guard db.changed else { throw StudyError.notReady }
            try db.run(
                """
                INSERT INTO review_events(id, card, ordinal, grade, reviewed, due) VALUES (?, ?, ?, ?, ?, ?)
                """,
                [id, .integer(card.id), .integer(ordinal), .text(grade.rawValue), .date(now), .date(due)])
            try protect(card.id, in: db)
            return due
        }
    }
}
