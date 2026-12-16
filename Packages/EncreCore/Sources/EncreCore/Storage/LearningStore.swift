import Foundation

extension CanvasStore {
    func knownLines(page: Int64, rule: String) throws -> [Data: String] {
        let rows = try database().query(
            "SELECT signature,content FROM handwriting_lines WHERE page=? AND rule=?",
            [.integer(page), .text(rule)]
        ) { (SQLRow($0).data(0), SQLRow($0).text(1)) }
        return Dictionary(rows, uniquingKeysWith: { first, _ in first })
    }

    func lessonRevisions(in notebook: Int64, includingDocuments: Bool = false) throws -> [Int64: Int64] {
        let rows = try database().query(
            """
            SELECT page,revision FROM study_pages a WHERE notebook=?
              AND NOT EXISTS (SELECT 1 FROM sample_pages WHERE page=a.page)
              AND (?=1 OR NOT EXISTS (SELECT 1 FROM pdf_pages WHERE page=a.page))
            """, [.integer(notebook), .integer(includingDocuments ? 1 : 0)]
        ) { (SQLRow($0).integer(0), SQLRow($0).integer(1)) }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    func lessonMemory(page: Int64) throws -> LessonMemory? {
        let data = try database().query(
            "SELECT lesson FROM learning_jobs WHERE page=? AND lesson IS NOT NULL", [.integer(page)]
        ) { SQLRow($0).data(0) }.first
        return data.flatMap { try? JSONDecoder().decode(LessonMemory.self, from: $0) }
    }

    func priorEvidence(page: Int64, protectedOnly: Bool = false, in db: Connection? = nil) throws -> [String: Evidence] {
        let rows = try (db ?? database()).query(
            """
            SELECT item_key,evidence FROM study_questions q WHERE page=? AND evidence IS NOT NULL AND NOT EXISTS(SELECT 1 FROM paper_cards c WHERE c.question=q.id)
              AND NOT EXISTS(SELECT 1 FROM review_points r WHERE r.question=q.id)
              AND (?=0 OR q.decision!='proposed' OR q.edits!=0)
            """,
            [.integer(page), .integer(protectedOnly ? 1 : 0)]
        ) { stmt in
            let row = SQLRow(stmt)
            return (row.text(0), try JSONDecoder().decode(Evidence.self, from: row.data(1)))
        }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    @discardableResult
    func finishLearning(
        _ job: AnalysisJob, unchanged: [String], drafts: [StudyDraft], facts: [NoteFact] = [],
        segments: [Evidence]? = nil, lesson: LessonMemory? = nil, chapter: (snapshot: ChapterSnapshot, fallback: LessonMemory)? = nil,
        document: DocumentGuide? = nil, declined: [String: Data] = [:], reading: ChapterSnapshot? = nil, at now: Date
    ) throws
        -> Bool
    {
        try database().transaction { db in
            guard case .learning = job.queue, try owns(job, in: db, at: now) else { return false }
            if let reading, try !reading.isCurrent(book: job.notebookID, in: db) {
                throw StudyError.outdated
            }
            let page = SQLValue.integer(job.pageID)
            let revision = SQLValue.integer(job.revision)
            if let document {
                guard try documentGuide(book: job.notebookID, page: job.pageID) == document else {
                    try db.run("""
                        UPDATE learning_jobs SET state='pending',lease=NULL,lease_until=NULL,ready=?,attempts=0
                        WHERE page=?
                        """, [.date(now), page])
                    return false
                }
                let hashes = declined.isEmpty ? Data() : try JSONEncoder().encode(Array(declined.values))
                try db.run("INSERT OR REPLACE INTO document_uses(page,signature,declined) VALUES(?,?,NULLIF(?,X''))",
                           [page, .blob(try document.signature()), .blob(hashes)])
                // A model explicitly declined a proposal that may predate the guide.
                // A user edit, dismissal or acceptance always wins a concurrent race.
                for key in declined.keys {
                    try db.run("""
                        DELETE FROM study_questions WHERE page=? AND item_key=? AND decision='proposed' AND edits=0
                        """, [page, .text(key)])
                }
            }
            var publish = facts
            if var lesson {
                if let chapter, try !chapter.snapshot.isCurrent(book: job.notebookID, in: db) {
                    lesson = chapter.fallback
                    publish = lesson.facts
                }
                // A retry can spend seconds in inference while the writer dismisses,
                // edits or accepts the current draft. A lease alone cannot detect that.
                let reserved = try priorEvidence(page: job.pageID, protectedOnly: true).values
                if !reserved.isEmpty {
                    lesson.analyzed.removeAll(where: reserved.contains)
                    lesson.deferred.removeAll(where: reserved.contains)
                    lesson.facts.removeAll { fact in
                        reserved.contains { $0 == fact.evidence || ($0.note == nil &&
                            ($0.focus == fact.evidence.focus || $0.focus == fact.evidence.note)) }
                    }
                    publish = lesson.facts
                }
                try db.run(
                    "UPDATE learning_jobs SET lesson=?,message=NULLIF(?, '') WHERE page=?",
                    [.blob(try JSONEncoder().encode(lesson)), .text(lesson.message ?? ""), page],
                    requireChange: true)
            }
            if job.pdfIndex == nil { try mergePoints(publish, job: job, at: now, in: db) }
            if let segments, job.pdfIndex == nil {
                try syncSegments(segments, page: job.pageID, revision: job.revision, facts: publish, in: db)
            }
            for key in unchanged {
                try db.run(
                    "UPDATE study_questions SET revision=?,rule=? WHERE page=? AND item_key=?",
                    [revision, job.queue.rule, page, .text(key)], requireChange: true)
            }
            let published = try publishDrafts(drafts, page: page, revision: revision, rule: job.queue.rule,
                                              printed: job.pdfIndex != nil, in: db)
            try db.run(
                """
                DELETE FROM study_questions WHERE page=? AND decision='proposed' AND (revision!=? OR (rule!=? AND edits=0))
                """, [page, revision, job.queue.rule])
            try db.run(
                """
                UPDATE learning_jobs SET state='completed',lease=NULL,lease_until=NULL,matches=?
                WHERE page=?
                """, [.integer(Int64(unchanged.count + published + publish.count)), page], requireChange: true)
            return true
        }
    }

    func publishDrafts(_ drafts: [StudyDraft], page: SQLValue, revision: SQLValue, rule: SQLValue,
                       printed: Bool, visual: Bool = false, in db: Connection) throws -> Int {
        // A PDF layout upgrade may move a word to another run and change
        // its item key without any edit to the actual page. Preserve user
        // decisions on the same selection, but not an identically named
        // selection elsewhere on the page.
        var protectedMarks = [Fragment]()
        if printed {
            protectedMarks = try db.query("""
                SELECT evidence FROM study_questions WHERE page=? AND revision=? AND (rule!=? OR ?=1)
                  AND evidence IS NOT NULL AND (edits>0 OR decision!='proposed')
                """, [page, revision, rule, .integer(visual ? 1 : 0)]) {
                    try JSONDecoder().decode(Evidence.self, from: SQLRow($0).data(0)).focus
                }
        }
        var published = 0
        for draft in drafts {
            let evidence = draft.input.evidence
            let box = evidence.focus.region
            if protectedMarks.contains(where: { old in
                old.region.overlapX(box) > 0 && old.region.overlapY(box) > 0
                    && (old.text.contains(evidence.focus.text) || evidence.focus.text.contains(old.text))
            }) { continue }
            published += 1
            try db.run(
                """
                INSERT INTO study_questions(page,item_key,revision,rule,x,y,width,height,excerpt,question,answer,evidence,method)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(page,item_key) DO UPDATE SET revision=excluded.revision,rule=excluded.rule,
                  x=excluded.x,y=excluded.y,width=excluded.width,height=excluded.height,excerpt=excluded.excerpt,
                  question=excluded.question,answer=excluded.answer,evidence=excluded.evidence,method=excluded.method
                WHERE study_questions.decision='proposed' AND study_questions.edits=0
                """,
                [
                    page, .text(draft.input.key), revision, rule,
                    .real(box.x), .real(box.y), .real(box.width), .real(box.height),
                    .text(evidence.excerpt),
                    .text(draft.question), .text(draft.answer), .blob(try JSONEncoder().encode(evidence)),
                    .text(draft.method.rawValue),
                ])
        }
        return published
    }

    /// Only the user can attach another page. Read its text and geometry back from the current index.
    public func edit(
        _ item: StudyQuestion, question: String, answer: String, focus: Fragment? = nil,
        reference: HandwritingMatch? = nil
    ) throws {
        let prompt = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let response = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !response.isEmpty, !prompt.utf8.contains(0), !response.utf8.contains(0),
            var evidence = item.evidence
        else { throw StudyError.outdated }
        if let focus {
            guard evidence.line.contains(focus) else { throw StudyError.outdated }
            evidence.focus = focus
        }
        let box = evidence.focus.region
        try database().transaction { db in
            try db.run(
                """
                UPDATE study_questions SET question=?,answer=?,method='edited',edits=edits+1,
                    x=?,y=?,width=?,height=?,evidence=?
                WHERE id=? AND edits=? AND decision='proposed' AND revision=? AND page=?
                AND EXISTS(SELECT 1 FROM study_pages a WHERE a.page=study_questions.page AND a.revision=study_questions.revision)
                """,
                [
                    .text(prompt), .text(response), .real(box.x), .real(box.y), .real(box.width),
                    .real(box.height),
                    .blob(try JSONEncoder().encode(evidence)), .integer(item.id), .integer(item.editVersion),
                    .integer(item.source.revision), .integer(item.source.pageID),
                ])
            guard db.changed else { throw StudyError.outdated }
            try invalidateRun(page: item.source.pageID, in: db)
            try db.run("DELETE FROM question_links WHERE question=?", [.integer(item.id)])
            if let reference {
                guard reference.source.pageID != item.source.pageID else { throw StudyError.outdated }
                try db.run(
                    """
                    INSERT INTO question_links(question,page,revision,signature,content,region)
                    SELECT ?,l.page,a.revision,l.signature,l.content,? FROM handwriting_lines l
                    JOIN active_handwriting a ON a.page=l.page JOIN handwriting_jobs j ON l.page=j.page
                    WHERE l.id=? AND l.page=? AND a.revision=? AND j.revision=a.revision AND j.state='completed'
                    AND j.rule=l.rule AND l.content=?
                    """,
                    [
                        .integer(item.id), .blob(try JSONEncoder().encode(reference.source.region)),
                        .integer(reference.id), .integer(reference.source.pageID),
                        .integer(reference.source.revision), .text(reference.text),
                    ])
                guard db.changed else { throw StudyError.outdated }
            }
        }
    }

    func linkedNotes(in db: Connection) throws -> [Int64: HandwritingMatch] {
        let rows = try db.query(
            """
            SELECT r.question,p.notebook,n.title,p.id,p.folio,
                   r.revision,p.revision,r.region,r.content,l.id,n.archived
            FROM question_links r JOIN pages p ON p.id=r.page JOIN notebooks n ON n.id=p.notebook
            LEFT JOIN handwriting_lines l ON l.page=r.page AND l.signature=r.signature
            """
        ) { stmt in
            let row = SQLRow(stmt)
            let source = SourceLocation(
                notebookID: row.integer(1), notebookTitle: row.text(2),
                pageID: row.integer(3), pageNumber: Int(row.integer(4)), revision: row.integer(5),
                currentRevision: row.integer(10) == 0 ? row.integer(6) : -1,
                region: try JSONDecoder().decode(PageRegion.self, from: row.data(7)))
            return (row.integer(0), HandwritingMatch(id: row.integer(9), source: source, text: row.text(8)))
        }
        return Dictionary(rows, uniquingKeysWith: { first, _ in first })
    }
}
