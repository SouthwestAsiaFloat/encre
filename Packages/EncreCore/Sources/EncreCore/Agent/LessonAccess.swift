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
    @ObservationIgnored private var renderer: InkRenderer?
    @ObservationIgnored private var arrangement: InkArrangement?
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
            LessonAccess { _, _, _ in throw CloudLesson.Failure.refused }
        }
    #endif

    init(send: @escaping Send) { self.send = send }

    public func enable(
        _ service: CloudLesson, key value: String, notebook id: Int64, store: CanvasStore,
        includeChapter: Bool = false, automaticChapters: Bool = false, combinesPages: Bool = false,
        includeStudyContext: Bool = false, render: InkRenderer? = nil, allowOverview: Bool = false, arrange: InkArrangement? = nil
    ) async throws {
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !includeStudyContext || combinesPages, render == nil || combinesPages,
              !allowOverview || render != nil, CloudLesson.valid(token) else { throw CloudLesson.Failure.invalid }
        stop()
        let grant = generation
        let versions = try await store.lessonRevisions(in: id)
        guard generation == grant, !versions.isEmpty else { throw CloudLesson.Failure.refused }
        baseline = versions
        renderer = render
        arrangement = allowOverview ? arrange : nil
        imagesLeft = render == nil ? 0 : Self.imageLimit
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

    private func perform(_ turn: TeachingTurn, grant: UUID) async throws -> String {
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
            imagesLeft -= 1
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
