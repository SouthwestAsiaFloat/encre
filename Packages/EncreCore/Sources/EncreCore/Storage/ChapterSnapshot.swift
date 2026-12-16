import Foundation

/// A short-lived dependency of a teaching turn. The notebook ID, revisions and
/// queue timestamps stay local. Even a rebuild at the same ink revision has a new ready time.
struct ChapterSnapshot: Sendable {
    struct Entry: Equatable, Sendable {
        let id, revision, boundary: Int64
        let title: String
        let indexed, recognized: Double?
        let reading: Int64
    }

    let version: OutlineVersion
    let entries: [Entry]
    let section: Range<Int>

    /// Segmentation can depend on a later automatic page and on the frequency
    /// of running headers. Check the cheap metadata vector, never ink or digests.
    func isCurrent(book: Int64, in db: Connection) throws -> Bool {
        let actual = try db.query(
            """
            SELECT p.id,p.revision,e.boundary,e.title,CASE WHEN o.state='completed' THEN o.ready END,
                   CASE WHEN h.state='completed' THEN h.ready END,c.id
            FROM pages p LEFT JOIN outline_edits e ON e.page=p.id
            LEFT JOIN outline_jobs o ON o.page=p.id AND o.rule=? AND o.revision=p.revision
            LEFT JOIN handwriting_jobs h ON h.page=p.id AND h.rule=? AND h.revision=p.revision
            LEFT JOIN chapter_readings c ON c.page=p.id AND c.rule=?
            WHERE p.notebook=? ORDER BY p.folio
            """, [.text(version.rule), .text(version.chapterInk ?? ""), .text(version.chapterRule), .integer(book)]
        ) { statement in
            let row = SQLRow(statement)
            return Entry(id: row.integer(0), revision: row.integer(1), boundary: row.integer(2),
                         title: row.text(3), indexed: row.isNull(4) ? nil : row.real(4),
                         recognized: row.isNull(5) ? nil : row.real(5), reading: row.integer(6))
        }
        return actual == entries
    }
}

extension CanvasStore {
    func isCurrent(_ snapshot: ChapterSnapshot, for job: AnalysisJob) throws -> Bool {
        try snapshot.isCurrent(book: job.notebookID, in: database())
    }

    /// A change elsewhere need not waste a valid turn. On a metadata miss
    /// only, project again and compare the exact section and its index stamps.
    /// The transaction will check the refreshed vector once more before publish.
    nonisolated func refreshedChapter(
        _ prior: LessonChapter, for job: AnalysisJob, version: OutlineVersion, ink: [Fragment]
    ) async throws -> LessonChapter? {
        if try await isCurrent(prior.snapshot, for: job) { return prior }
        guard let fresh = try await lessonChapter(for: job, version: version, ink: ink),
              fresh.section == prior.section,
              fresh.snapshot.entries[fresh.snapshot.section] == prior.snapshot.entries[prior.snapshot.section],
              try await isCurrent(fresh.snapshot, for: job) else { return nil }
        return fresh
    }

    /// Use the same local projection as the notebook UI. The job may run before
    /// the outline queue, especially on resume. Bridge the current slot and
    /// immediate neighbours only, using already committed transcriptions. Do not
    /// start extra recognition, call a model or persist a provisional digest.
    nonisolated func lessonChapter(
        for job: AnalysisJob, version: OutlineVersion, ink: [Fragment]
    ) async throws -> LessonChapter? {
        let (rows, _, stamps) = try await readOutline(notebookID: job.notebookID, version: version)
        guard let i = rows.firstIndex(where: { $0.id == job.pageID }) else { return nil }
        let page = rows[i]
        guard page.revision == job.revision, !page.isPDF, page.state != .sample else { return nil }
        var pages = rows
        for j in max(0, i - 1)...min(rows.count - 1, i + 1) {
            let row = rows[j]
            guard row.state == .processing, !row.isPDF else { continue }
            let text: [Fragment]
            if j == i {
                text = ink
            } else {
                guard rows[max(i, j)].boundary != .start, let rule = version.handwriting else { continue }
                text = try await outlineInk(page: row.id, revision: row.revision, rule: rule)
            }
            guard !text.isEmpty, let provisional = await PageIndexer().digest(ink: text, printLayout: nil)
            else { continue }
            pages[j] = OutlinePage(
                id: row.id, number: row.number, revision: row.revision, state: .ready,
                digest: provisional, isPDF: false, boundary: row.boundary, chapterName: row.chapterName, source: nil, insight: row.insight)
        }
        try Task.checkCancellation()
        let section = await outlineProjector.chapter(
            book: job.notebookID, rule: version.rule, pages: pages, index: i)
        guard let first = section.first, let last = section.last,
              section.allSatisfy({ !$0.isPDF && $0.state != .sample })
        else { return nil }
        return LessonChapter(
            section: section, page: page,
            snapshot: ChapterSnapshot(version: version, entries: stamps, section: (first.number - 1)..<last.number))
    }
}

extension CanvasStore {
    /// Use the same projected, revision-checked observations as the index.
    /// Only consult source pages in this slice. Never infer a notebook-wide language.
    nonisolated func orient(_ input: StudySlice, version: OutlineVersion, method: GenerationMethod) async throws -> StudySlice {
        let (pages, _, stamps) = try await readOutline(notebookID:input.book,version:version)
        var slice = input
        let ids = Set(input.sources.map(\.page))
        for page in pages where ids.contains(page.id) {
            guard let source = input.sources.first(where:{ $0.page == page.id }), source.revision == page.revision,
                  let name = IndexedLanguage.name(for:page,method:method) else { continue }
            slice.languages[page.id] = name
        }
        if !slice.languages.isEmpty {
            slice.languageSnapshot = ChapterSnapshot(version:version,entries:stamps,section:0..<stamps.count)
        }
        try await checkRun(slice)
        return slice
    }
}

extension CanvasStore {
    nonisolated func contextualized(_ input: StudySlice, version: OutlineVersion,
                                    method: GenerationMethod) async throws -> StudySlice {
        let (rows, full, stamps) = try await readOutline(notebookID:input.book,version:version)
        // Filter before projection, so even a chapter boundary or link cannot
        // be inherited from another service's reading.
        let pages = rows.map { item in
            var row = item
            if row.insight?.method != method || (row.insight?.includesDocument == true && !StudyEdits.documents) {
                row.insight = nil
            }
            return row
        }
        let view = await outlineProjector.build(book:input.book, rule:version.rule, pages:pages, full:full)
        var slice = input
        slice.hints = try StudyContext.select(from:view, for:input, method:method)
        if !slice.hints.isEmpty {
            slice.languageSnapshot = ChapterSnapshot(version:version, entries:stamps, section:0..<stamps.count)
        }
        try await checkRun(slice)
        return slice
    }
}
