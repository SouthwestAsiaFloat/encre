import Foundation

public struct SourceLocation: Sendable, Equatable {
    public let notebookID: Int64
    public let notebookTitle: String
    public let pageID: Int64
    public let pageNumber: Int
    public let revision: Int64
    public let currentRevision: Int64
    public let region: PageRegion
    public func locating(_ region: PageRegion) -> SourceLocation {
        SourceLocation(
            notebookID: notebookID, notebookTitle: notebookTitle, pageID: pageID, pageNumber: pageNumber,
            revision: revision, currentRevision: currentRevision, region: region)
    }
    public var isCurrent: Bool { revision == currentRevision }
}

public struct StudyQuestion: Identifiable, Sendable, Equatable {
    public enum Decision: String, Sendable {
        case proposed, accepted, dismissed
    }

    public let id: Int64
    public let source: SourceLocation
    public let excerpt: String
    public let question: String
    public let answer: String
    public let decision: Decision
    public internal(set) var exercise: Exercise?
    public internal(set) var evidence: Evidence?
    public internal(set) var method: GenerationMethod = .sample
    public internal(set) var reference: HandwritingMatch?
    public internal(set) var citations: [HandwritingMatch] = []
    public internal(set) var objectives: [String] = []
    public internal(set) var paperID: Int64?
    public internal(set) var editVersion: Int64 = 0
}

public struct ReviewCard: Identifiable, Sendable, Equatable {
    public var id: Int64 { item.id }
    public let item: StudyQuestion
    public let reviewCount: Int
    public let due: Date
    public let archived: Bool
    public let needsConfirmation: Bool
    /// All new automatic cards produced by one settled page revision share a batch.
    public internal(set) var batch: Date? = nil

    public func isDue(at time: Date) -> Bool { !archived && !needsConfirmation && due <= time }
}

public enum ReviewGrade: String, CaseIterable, Sendable {
    case again, hard, good, easy
}

public struct ReviewEntry: Identifiable, Sendable, Equatable {
    public let id: String
    public let cardID: Int64
    public let question: String
    public let grade: ReviewGrade
    public let reviewedAt: Date
    public let nextDue: Date
}

public struct PageAnalysis: Identifiable, Sendable, Equatable {
    public enum State: String, Sendable {
        case pending, running, completed, failed

        public var isProcessing: Bool { self == .pending || self == .running }
    }

    public var id: Int64 { pageID }
    public let notebookID: Int64
    public let title: String
    public let pageID: Int64
    public let revision: Int64
    public let state: State
    public let attempts: Int
    public let message: String?
    public let matchCount: Int
    public internal(set) var isSample = true
}

/// Mutually inconsistent answers on current pages are not scheduled. Both sources
/// remain available while a learner corrects or qualifies the original statements.
public struct PausedSource: Sendable, Equatable, Identifiable {
    public let id: String
    public let cue, answer: String
    public let source: SourceLocation
}

public struct StudyOverview: Sendable, Equatable {
    public let analyses: [PageAnalysis]
    public let suggestions: [StudyQuestion]
    public let dismissed: [StudyQuestion]
    public let cards: [ReviewCard]
    public let conflicts: [PausedSource]
    public let recentReviews: [ReviewEntry]
    public var hasSamples: Bool { analyses.contains(where: \.isSample) }
    public var hasStudy: Bool { !analyses.isEmpty || !cards.isEmpty || !suggestions.isEmpty }
}

public enum StudyError: LocalizedError, Sendable, Equatable {
    case outdated
    case notReady
    case conflictingEvent

    public var errorDescription: String? {
        switch self {
        case .outdated: "来源或卡片状态已变化，请刷新后重试。"
        case .notReady: "这张卡片尚未到期，或来源需要确认。"
        case .conflictingEvent: "本次评分与已有记录不一致。"
        }
    }
}
