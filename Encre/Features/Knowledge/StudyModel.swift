import EncreCore
import SwiftUI

@MainActor @Observable
final class StudyModel {
    private let store: CanvasStore
    private let runtime: AgentRuntime
    private(set) var overview: StudyOverview?
    private(set) var busy = false
    private(set) var composing = false
    private(set) var report: StudyCoverage?
    private(set) var paperMessage: String?
    private var reportBook: Int64?
    @ObservationIgnored private var paperTask: Task<Void, Never>?
    @ObservationIgnored private var paperToken = UUID()

    func cancelPaper() {
        paperToken = UUID()
        paperTask?.cancel()
        paperTask = nil
        composing = false
        paperMessage = nil
        report = nil
        reportBook = nil
    }

    func preparePaper(_ id: Int64, access: LessonAccess, generate: Bool = true, focus: Int64? = nil) {
        guard !composing else { return }
        cancelPaper()
        reportBook = id
        let token = paperToken
        let canGenerate = access.provider == nil ? DeviceProposal.available : access.combinesPages
        composing = generate && canGenerate
        paperTask = Task {
            defer {
                if token == paperToken { composing = false; paperTask = nil }
            }
            do {
                var info = try await store.coverage(in: id)
                guard !Task.isCancelled else { return }
                report = info
                guard composing else { return }
                for _ in 0..<120 where info.waiting > 0 {
                    try await Task.sleep(for: .milliseconds(250))
                    info = try await store.coverage(in: id)
                }
                try Task.checkCancellation()
                guard info.waiting == 0 else { throw StudyError.notReady }
                if access.automaticChapters, access.provider == .deepseek {
                    try await runtime.prepareUnified(in: id, focus: focus, access: access, local: DeviceProposal.respond)
                } else {
                    if access.automaticChapters, let version = runtime.outlineVersion {
                        try await access.refreshChapters(in: id, store: store, index: version, focus: focus)
                        try Task.checkCancellation()
                        guard access.notebook == id else { throw CancellationError() }
                    }
                    if info.pending > 0 || access.allowsInk {
                        _ = try await access.compose(in: id, store: store, index: runtime.outlineVersion, local: DeviceProposal.respond)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                paperMessage = "未完成组卷。请检查识别进度、模型和剩余额度，待补内容已留在本机。"
            }
            guard !Task.isCancelled else { return }
            await refresh()
        }
    }
    private var runtimeProblem: String?
    private var readProblem: String?
    var problem: String? { runtimeProblem ?? readProblem }
    var issue: String?
    @ObservationIgnored private var refreshID = 0

    init(store: CanvasStore, runtime: AgentRuntime) {
        self.store = store
        self.runtime = runtime
    }

    func sceneChanged(_ phase: ScenePhase) {
        if phase == .active {
            Task { await runtime.resume() }
        } else if phase == .background {
            cancelPaper()
            Task { await runtime.suspend() }
        }
    }

    func wake() { Task { await runtime.wake() } }

    func handle(_ event: AgentRuntime.Event) async {
        switch event {
        case .changed:
            runtimeProblem = nil
            await refresh()
        case .unavailable(let reason): runtimeProblem = reason
        }
    }

    func refresh() async {
        refreshID += 1
        let request = refreshID
        do {
            let next = try await store.studyOverview()
            guard request == refreshID else { return }
            overview = next
            if let book = reportBook {
                let info = try await store.coverage(in: book)
                guard request == refreshID, book == reportBook else { return }
                report = info
            }
            readProblem = nil
        } catch {
            if request == refreshID { readProblem = error.localizedDescription }
        }
    }

    func decide(_ question: StudyQuestion, as decision: StudyQuestion.Decision) {
        perform { try await self.store.decide(question, as: decision) }
    }

    func edit(
        _ item: StudyQuestion, question: String, answer: String, focus: Fragment?, link: HandwritingMatch?
    ) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            try await store.edit(item, question: question, answer: answer, focus: focus, reference: link)
            await refresh()
            return true
        } catch {
            issue = error.localizedDescription
            await refresh()
            return false
        }
    }

    /// The note can change while the review sheet is visible or a response is in flight.
    func feedback(
        for card: ReviewCard, answer: String, access: LessonAccess, recipient: CloudLesson?
    ) async throws -> AnswerFeedback {
        func checkCurrent() async throws {
            try Task.checkCancellation()
            let snapshot = try await store.studyOverview()
            guard snapshot.cards.contains(card), card.isDue(at: .now) else { throw StudyError.outdated }
        }
        try await checkCurrent()
        let feedback: AnswerFeedback
        if let recipient {
            feedback = try await access.feedback(for: card.item, answer: answer, consentingTo: recipient)
        } else {
            feedback = try await IncrementalModel.checkAnswer(answer, for: card.item, onDevice: DeviceProposal.respond)
        }
        try await checkCurrent()
        return feedback
    }

    func rate(_ card: ReviewCard, grade: ReviewGrade, event: UUID) {
        perform { try await self.store.rate(card, grade: grade, eventID: event) }
    }

    func keep(_ card: ReviewCard) {
        perform { try await self.store.keepCard(card) }
    }

    func withdraw(_ card: ReviewCard) {
        perform { try await self.store.withdrawExercise(card) }
    }

    func archive(_ card: ReviewCard) {
        perform { try await self.store.setCardArchived(!card.archived, cardID: card.id) }
    }

    func retry(_ pageID: Int64) {
        perform {
            try await self.store.retryAnalysis(pageID: pageID)
            self.wake()
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await operation() } catch { issue = error.localizedDescription }
            await refresh()
        }
    }
}
