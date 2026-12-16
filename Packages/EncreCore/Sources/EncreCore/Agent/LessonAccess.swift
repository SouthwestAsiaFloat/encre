import Foundation
import Observation

/// A single, explicit foreground grant. Neither the key nor the permission goes to SQLite.
/// Check it again before every request and after every await that can straddle a revocation.
@MainActor @Observable
public final class LessonAccess {
    public static let limit = 20
    nonisolated public static let imageLimit = 6
    public private(set) var imagesLeft = 0
    public private(set) var allowsOverview = false
    public private(set) var allowsDocuments = false
    @ObservationIgnored private var renderer: InkRenderer?
    @ObservationIgnored private var arrangement: InkArrangement?
    @ObservationIgnored private var chapterPanel: InkArrangement?
    public var allowsInk: Bool { renderer != nil && imagesLeft > 0 }
    public private(set) var provider: CloudLesson?
    public private(set) var notebook: Int64?
    public private(set) var remaining = 0
    public private(set) var includesChapter = false
    public private(set) var includesStudyContext = false
    public private(set) var combinesPages = false
    public private(set) var automaticChapters = false

    typealias Send = @Sendable (CloudLesson, TeachingTurn, String) async throws -> String
    private let send: Send
    @ObservationIgnored private var key = ""
    @ObservationIgnored private var baseline = [Int64: Int64]()
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var calls = [UUID: Task<String, Error>]()

    public convenience init() {
        self.init { try await $0.respond($1, key: $2) }
    }

    #if DEBUG && targetEnvironment(simulator)
        public static func offlineForUITesting() -> LessonAccess {
            LessonAccess { service, turn, _ in
                guard service == .deepseek,
                      let reply = ProcessInfo.processInfo.environment["ENCRE_TEST_COMPOSITE_REPLY"]
                else { throw CloudLesson.Failure.refused }
                _ = try service.payload(turn)
                if turn.purpose == .chapters { return "{}" }
                guard turn.purpose == .readInk, turn.view?.region == .whole,
                      turn.prompt.contains("\"delta\""), turn.prompt.contains("\"pen\"")
                else { throw CloudLesson.Failure.invalid }
                return reply
            }
        }
    #endif

    init(send: @escaping Send) { self.send = send }

    public func enable(
        _ service: CloudLesson, key value: String, notebook id: Int64, store: CanvasStore,
        includeChapter: Bool = false, automaticChapters: Bool = false, combinesPages: Bool = false,
        includeStudyContext: Bool = false, render: InkRenderer? = nil, allowOverview: Bool = false, arrange: InkArrangement? = nil,
        chapterPanel: InkArrangement? = nil, allowDocuments: Bool = false
    ) async throws {
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !allowDocuments || (service == .deepseek && automaticChapters && includeStudyContext && allowOverview),
              !includeStudyContext || combinesPages, render == nil || combinesPages,
              !allowOverview || render != nil, CloudLesson.valid(token) else { throw CloudLesson.Failure.invalid }
        stop()
        let grant = generation
        let versions = try await store.lessonRevisions(in: id, includingDocuments: allowDocuments)
        guard generation == grant, !versions.isEmpty else { throw CloudLesson.Failure.refused }
        baseline = versions
        renderer = render
        arrangement = allowOverview ? arrange : nil
        self.chapterPanel = allowOverview ? chapterPanel : nil
        imagesLeft = render == nil ? 0 : Self.imageLimit
        allowsDocuments = allowDocuments
        allowsOverview = allowOverview
        self.combinesPages = combinesPages
        includesStudyContext = includeStudyContext
        includesChapter = includeChapter
        self.automaticChapters = (includeChapter || combinesPages) && automaticChapters
        notebook = id
        key = token
        remaining = Self.limit
        provider = service
    }

    public func stop() {
        generation = UUID()
        for call in calls.values { call.cancel() }
        calls.removeAll()
        remaining = 0
        imagesLeft = 0
        renderer = nil
        arrangement = nil
        chapterPanel = nil
        allowsDocuments = false
        allowsOverview = false
        includesStudyContext = false
        includesChapter = false
        automaticChapters = false
        combinesPages = false
        provider = nil
        notebook = nil
        key = ""
        baseline = [:]
    }

    func model(notebook id: Int64, page: Int64, revision: Int64) -> IncrementalModel? {
        guard notebook == id, revision > (baseline[page] ?? 0), let provider, remaining > 0 else { return nil }
        let grant = generation
        var model = IncrementalModel.teaching(available: { true }, understandChapters: automaticChapters && remaining >= 3) { [weak self] turn in
            guard let self else { throw CloudLesson.Failure.refused }
            return try await self.perform(turn, grant: grant)
        }
        model.method = provider.method
        model.collectOnly = combinesPages
        model.useChapterContext = includesChapter
        return model
    }

    /// A page-level consent never grants access to the pending cross-page backlog.
    public func compose(in book: Int64, store: CanvasStore, index: OutlineVersion? = nil,
                        local: @escaping IncrementalModel.Respond) async throws -> StudyCoverage {
        guard let provider else {
            return try await StudyComposer.run(in: book, store: store, method: .device, independent: true, index: index, useStudyContext: true, respond: local)
        }
        guard notebook == book, combinesPages, remaining > 0 else { throw CloudLesson.Failure.refused }
        let grant = generation
        let vision = allowsInk ? renderer.map {
            VisualAccess(revisions: baseline, wholePage: allowsOverview, render: $0, arrange: arrangement)
        } : nil
        return try await StudyComposer.run(in: book, store: store, method: provider.method,
                                           independent: true, vision: vision, index: includesChapter || includesStudyContext ? index : nil,
                                           useStudyContext: includesStudyContext, imageBudget: { [weak self] in
                                               await self?.imagesLeft ?? 0
                                           }, remaining: { [weak self] in
                                               await self?.remaining ?? 0
                                           }) { [weak self] turn in
            guard let self, turn.forCollection else { throw CloudLesson.Failure.refused }
            return try await self.perform(turn, grant: grant)
        }
    }

    /// Feedback is optional and requires a separate tap for this specific answer.
    /// Never forward another provider's card, prior attempts, evidence or notebook titles.
    public func reviewer(for item: StudyQuestion) -> CloudLesson? {
        guard let provider, remaining > 0, notebook == item.source.notebookID, item.source.isCurrent,
              provider.method == item.method, let exercise = item.exercise, exercise.kind != .choice
        else { return nil }
        return provider
    }

    public func feedback(for item: StudyQuestion, answer: String, consentingTo service: CloudLesson) async throws -> AnswerFeedback {
        guard reviewer(for: item) == service else { throw CloudLesson.Failure.refused }
        let turn = try TeachingTurn.feedback(question: item.question, solution: item.answer, answer: answer)
        return try await TeachingTurn.feedback(from: perform(turn, grant: generation), answer: answer)
            .checked(question: item.question, solution: item.answer, answer: answer)
    }

    private func perform(_ turn: TeachingTurn, grant: UUID, extra: [ChapterObservation.Source] = []) async throws -> String {
        try Task.checkCancellation()
        guard grant == generation, let provider, remaining > 0, !turn.includesBackground || includesChapter || (turn.purpose == .chapters && automaticChapters),
              !turn.includesStudyContext || (includesStudyContext && turn.forCollection && combinesPages),
              !turn.forCollection || combinesPages,
              turn.purpose != .chapters || (automaticChapters && remaining >= 3)
        else { throw CloudLesson.Failure.refused }
        if turn.purpose == .survey {
            guard allowsInk else { throw CloudLesson.Failure.refused }
        }
        if let image = turn.view {
            guard turn.purpose == .readInk, allowsInk, baseline[image.page] == image.revision,
                  image.region.width * image.region.height <= 0.4 || allowsOverview else {
                throw CloudLesson.Failure.refused
            }
            guard extra.isEmpty || (allowsOverview && automaticChapters && image.region == .whole
                && extra.count < imagesLeft && extra.allSatisfy({ baseline[$0.id] == $0.revision }))
            else { throw CloudLesson.Failure.refused }
            imagesLeft -= 1 + extra.count
        }
        remaining -= 1
        let id = UUID()
        let work = Task { [send, key] in
            try Task.checkCancellation()
            return try await send(provider, turn, key)
        }
        calls[id] = work
        defer {
            if grant == generation {
                calls[id] = nil
                if remaining == 0 && calls.isEmpty { stop() }
            }
        }
        do {
            let text = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: { work.cancel() }
            try Task.checkCancellation()
            guard grant == generation else { throw CloudLesson.Failure.refused }
            return text
        } catch {
            if turn.forCollection && (grant != generation || Task.isCancelled) { throw CancellationError() }
            // Do not retry broken credentials on each pause. Dismissing a feedback view
            // cancels just its own optional request, without interrupting ongoing authoring.
            if grant == generation && !Task.isCancelled { stop() }
            throw CloudLesson.Failure.refused
        }
    }
}

extension LessonAccess {
    /// Process the pages already saved before the study sheet opened. Unlike model(...),
    /// this is never called by a save, a search or a keychain restore.
    @discardableResult
    public func refreshChapters(in book: Int64, store: CanvasStore, index: OutlineVersion,
                                focus: Int64? = nil) async throws -> Int {
        guard let service = provider, notebook == book, automaticChapters, combinesPages,
              includesStudyContext else { throw CloudLesson.Failure.refused }
        let grant = generation
        var attempted = Set<Int64>()
        // Adjacent focus pages can yield the same reading after an invalid response.
        // Keep this small history only for the duration of this foreground operation.
        var submitted = [(stamps: [InkBatch.Stamp], turn: TeachingTurn)]()
        var written = 0
        // Bound catch-up so a long backlog cannot consume the question and review budget.
        while attempted.count < 3 && remaining >= 6 {
            try Task.checkCancellation()
            guard grant == generation,
                  let batch = try await store.nextInkBatch(in: book, version: index, revisions: baseline,
                      method: service.method, priority: focus, ignoring: attempted) else { break }
            attempted.insert(batch.page)
            guard grant == generation else { throw CancellationError() }
            let turn: TeachingTurn
            var extra = [ChapterObservation.Source]()
            if service == .deepseek {
                var image: InkView?
                var positions = [Int]()
                if allowsOverview, imagesLeft > 1, let renderer {
                    let pages = batch.stamps.indices
                    let desired = chapterPanel == nil || pages.count >= imagesLeft ? [batch.focus] : Array(pages)
                    var pieces = [Data]()
                    for i in desired {
                        try Task.checkCancellation()
                        let source = batch.stamps[i].source
                        guard let saved = try? await store.drawing(for: source.id), saved.revision == source.revision,
                              let bytes = saved.data, let jpeg = try? await renderer(bytes, .whole),
                              jpeg.count <= 1_000_000, jpeg.starts(with: [255,216,255]) else { break }
                        pieces.append(jpeg)
                    }
                    if pieces.count == desired.count,
                       let jpeg = pieces.count == 1 ? pieces.first : try? chapterPanel?(pieces, desired.map { $0 + 1 }),
                       jpeg.count <= 1_000_000, jpeg.starts(with: [255,216,255]) {
                        positions = desired
                        extra = desired.filter { $0 != batch.focus }.map { batch.stamps[$0].source }
                        image = .init(page: batch.page, revision: batch.stamps[batch.focus].source.revision,
                                      region: .whole, jpeg: jpeg)
                    }
                }
                turn = try batch.input.turn(image: image, positions: positions)
            } else {
                turn = try .chapters(batch.input.lines.map { $0.map(\.text) })
            }
            guard try await store.current(batch, version: index), generation == grant else { break }
            if submitted.contains(where: {
                $0.stamps == batch.stamps && $0.turn.purpose == turn.purpose
                    && $0.turn.instructions == turn.instructions && $0.turn.prompt == turn.prompt
                    && $0.turn.view?.jpeg == turn.view?.jpeg
            }) { continue }
            submitted.append((batch.stamps, turn))
            let answer = try await perform(turn, grant: grant, extra: extra)
            try Task.checkCancellation()
            guard generation == grant else { throw CancellationError() }
            // A malformed interpretation may not block independent question generation.
            do {
                if try await store.publishInk(batch, answer: answer, method: service.method, version: index) {
                    written += 1
                }
            } catch is DecodingError { continue }
              catch CloudLesson.Failure.invalid { continue }
        }
        return written
    }
}

extension LessonAccess {
    struct StudyGrant: Sendable {
        let generation: UUID
        let revisions: [Int64: Int64]
        let documents, overview: Bool
        let images: Int
        let reader: UnifiedReading
    }

    func studyGrant(in book: Int64) throws -> StudyGrant {
        guard provider == .deepseek, notebook == book, automaticChapters, combinesPages,
              includesStudyContext else { throw CloudLesson.Failure.refused }
        let grant = generation
        let reader = UnifiedReading { [weak self] turn in
            guard let self, (turn.purpose == .chapters && turn.view == nil) || (turn.purpose == .readInk && turn.view != nil)
            else { throw CloudLesson.Failure.refused }
            return try await self.perform(turn, grant: grant, extra: UnifiedImages.extra)
        }
        return StudyGrant(generation: grant, revisions: baseline, documents: allowsDocuments,
                          overview: allowsOverview, images: imagesLeft, reader: reader)
    }

    func check(_ grant: StudyGrant) throws {
        try Task.checkCancellation()
        guard generation == grant.generation else { throw CancellationError() }
    }

    func refreshUnified(in book: Int64, store: CanvasStore, index: OutlineVersion,
                        changed: Set<Int64>, documents: [Int64: UnifiedReading.Sheet] = [:],
                        session: StudyGrant? = nil) async throws -> Int {
        let scope = try session ?? studyGrant(in: book)
        try check(scope)
        guard notebook == book, documents.isEmpty || scope.documents else { throw CloudLesson.Failure.refused }
        let grant = scope.generation
        let (pages, _, _) = try await store.readOutline(notebookID: book, version: index)
        var approved = [Int64: UnifiedReading.Sheet]()
        for page in pages where page.state != .sample && scope.revisions[page.id] == page.revision {
            if page.isPDF {
                approved[page.id] = documents[page.id]
            } else if let rule = index.chapterInk {
                let rows = try await store.outlineInk(page: page.id, revision: page.revision, rule: rule)
                approved[page.id] = .init(revision: page.revision, rows: rows)
            }
        }
        var reader = scope.reader
        // Reserve the image budget for actual annotated-page questions in mixed books.
        if documents.isEmpty, allowsOverview, let renderer, let chapterPanel, !StudyEdits.changes.isEmpty {
            let approvedPages = approved
            reader.illustrate = { [weak self] ids in
                guard let first = ids.first, let head = approvedPages[first], ids.count <= 5,
                      let remainingImages = await self?.imagesLeft, ids.count < remainingImages else { return nil }
                var pieces = [Data]()
                for id in ids {
                    let ink = try await store.drawing(for:id)
                    guard ink.revision == approvedPages[id]?.revision, let bytes = ink.data else { throw StudyError.outdated }
                    pieces.append(try await renderer(bytes,.whole))
                }
                let jpeg = pieces.count == 1 ? pieces[0] : try chapterPanel(pieces,Array(1...ids.count))
                return InkView(page:first,revision:head.revision,region:.whole,jpeg:jpeg)
            }
        }
        guard generation == grant else { throw CancellationError() }
        return try await reader.refresh(in: book, store: store, version: index, allowed: approved,
                                        changed: changed, limit: min(3, max(0, remaining - 5)))
    }
}
