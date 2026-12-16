import CryptoKit
import Foundation

/// One ordered notebook, one set of approved revisions. Page type selects
/// only the local decoder. The model determines meaning and chapter edges.
struct UnifiedStudy: Sendable {
    let book: Int64
    let store: CanvasStore
    let engine: LearningEngine
    let version: OutlineVersion

    func run(focus: Int64?, access: LessonAccess, local: @escaping IncrementalModel.Respond) async throws {
        let grant = try await access.studyGrant(in: book)
        let pages = try await store.pages(in: book)
        let (outline, _, _) = try await store.readOutline(notebookID: book, version: version)
        guard pages.map(\.id) == outline.map(\.id) else { throw StudyError.outdated }
        let completed = try await store.studiedRevisions(book)
        let visible = pages.indices.filter { !pages[$0].isSample && grant.revisions[pages[$0].id] == outline[$0].revision }
        let current = pages.firstIndex { $0.id == focus }
        let edited = visible.filter { outline[$0].revision > 0 && completed[pages[$0].id] != outline[$0].revision }
            .sorted { abs($0 - (current ?? 0)) < abs($1 - (current ?? 0)) }
        let printed = grant.documents ? Array(edited.filter { pages[$0].pdfIndex != nil }.prefix(grant.images)) : []
        let ink = visible.filter { pages[$0].pdfIndex == nil && outline[$0].revision > 0 }
        let hand = grant.overview ? Array(edited.filter { pages[$0].pdfIndex == nil }.prefix(grant.images)) : []
        let targets = Dictionary(uniqueKeysWithValues: printed.map { (pages[$0].id, outline[$0].revision) })
        if !targets.isEmpty {
            for attempt in 0...120 {
                try await access.check(grant)
                if try await !store.awaitingLocalStudy(targets) { break }
                guard attempt < 120 else { throw StudyError.notReady }
                try await Task.sleep(for: .milliseconds(250))
            }
        }

        var deltas = [Int64: InkDelta]()
        var progress = [Int64: StudyProgress]()
        for i in printed + hand {
            let id = pages[i].id
            let saved = try await store.drawing(for: id)
            guard saved.revision == grant.revisions[id], let bytes = saved.data else { throw StudyError.outdated }
            let item = StudyProgress(page: id, revision: saved.revision, strokes: try engine.geometry(bytes).strokes)
            progress[id] = item
            deltas[id] = item.delta(from: try await store.previousInk(id))
        }
        var documents = [Int64: UnifiedReading.Sheet]()
        var notes = [Int64: [Fragment]]()
        var scanned = Set<Int64>()
        let active = printed.filter { deltas[pages[$0].id]?.hasNewInk == true }
        let anchors = active + ink.filter { outline[$0].insight == nil }
        let needed = Set(anchors.flatMap { i -> [Int] in
            var result = [i]
            if i > 0 && outline[i].boundary != .start { result.append(i - 1) }
            if i+1 < pages.count && outline[i+1].boundary != .start { result.append(i + 1) }
            return result
        })
        for i in visible where grant.documents && needed.contains(i) {
            guard let index = pages[i].pdfIndex else { continue }
            let id = pages[i].id
            try await access.check(grant)
            let layout: PrintLayout
            if let cached = try await store.layout(page: id, parser: engine.parser) {
                layout = cached
            } else {
                layout = try await engine.read(store.pdfOriginal(page: id), index)
                try await store.cache(layout, page: id, parser: engine.parser)
            }
            if layout.scanned { scanned.insert(id) }
            let guide = try await store.documentGuide(book: book, page: id)
            let rows = MarkGrouping(layout).printedLines
            if let rule = version.chapterInk {
                notes[id] = try await store.outlineInk(page: id, revision: outline[i].revision, rule: rule)
            }
            documents[id] = .init(revision: outline[i].revision, rows: rows, heading: guide?.title,
                                  annotations: progress[id]?.stamps.map(\.region) ?? [])
        }

        var sheets = [Int64: UnifiedReading.Sheet]()
        for (id, sheet) in documents {
            let lines = (notes[id] ?? []) + sheet.rows
            let delta = deltas[id] ?? InkDelta(before: [], now: [])
            let indices = delta.rows(lines, relativePage: 0, budget: 2550)
            sheets[id] = .init(revision: sheet.revision, rows: indices.map { lines[$0] },
                               heading: sheet.heading, annotations: sheet.annotations)
        }
        for i in printed where !needed.contains(i) {
            documents[pages[i].id] = .init(revision: outline[i].revision, rows: [])
        }
        let changed = Set((ink + active).filter {
            outline[$0].insight?.method != .deepSeek || outline[$0].insight?.regions.isEmpty != false
        }.map { pages[$0].id })
        try await StudyEdits.$changes.withValue(deltas) {
            if !changed.isEmpty {
                do {
                    _ = try await access.refreshUnified(in: book, store: store, index: version,
                                                         changed: changed, documents: sheets, session: grant)
                } catch is DecodingError {} catch CloudLesson.Failure.invalid {} catch StudyError.notReady {}
            }
            try await access.check(grant)
            var evidence = documents
            if let rule = version.chapterInk {
                for i in ink where needed.contains(i) && !printed.isEmpty {
                    let id = pages[i].id, revision = outline[i].revision
                    let rows = try await store.outlineInk(page: id, revision: revision, rule: rule)
                    evidence[id] = .init(revision: revision, rows: rows)
                }
            }
            for i in printed {
                try await access.check(grant)
                let id = pages[i].id
                guard let index = pages[i].pdfIndex, let delta = deltas[id], let item = progress[id],
                      let composite = engine.composite else { throw StudyError.notReady }
                let saved = try await store.drawing(for: id)
                guard saved.revision == item.revision, let raw = saved.data else { throw StudyError.outdated }
                let jpeg = delta.hasNewInk ? try await composite(store.pdfOriginal(page: id), index, raw) : Data()
                let image = UnifiedReading.AnnotatedPage(page: id, revision: item.revision, jpeg: jpeg,
                    drawingHash: Data(SHA256.hash(data: raw)), delta: delta)
                try await access.check(grant)
                _ = try await grant.reader.readEdits(in: book, store: store, version: version, page: image,
                    authorized: evidence, notes: notes[id] ?? [], scanned: scanned.contains(id),
                    policy: .preferVerbatim, destination: .foreground(item))
            }
            guard !ink.isEmpty else { return }
            try await access.check(grant)
            let coverage = try await StudyEdits.$documents.withValue(grant.documents) {
                try await access.check(grant)
                return try await access.compose(in: book, store: store, index: version, local: local)
            }
            if coverage.pending == 0 && coverage.waiting == 0 {
                try await access.check(grant)
                try await store.rememberHandwriting(hand.compactMap { progress[pages[$0].id] })
            }
        }
    }
}
