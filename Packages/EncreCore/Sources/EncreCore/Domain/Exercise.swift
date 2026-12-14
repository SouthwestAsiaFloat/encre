import Foundation

/// A way to practise a knowledge point. Changing the wording or the direction of a
/// translation must not create a new learning history for the same source relation.
public struct Exercise: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case choice, cloze, translate, compare, correct, apply, recall
    }

    public let kind: Kind
    public let solution: String
    public let wrong: [String]
    public internal(set) var explanation: String

    /// No answer letters are persisted. The view shuffles once per attempt.
    public var choices: [String] { kind == .choice ? wrong + [solution] : [] }
}

/// Advice for the learner only. It never writes a grade or changes a due date.
public struct AnswerFeedback: Codable, Equatable, Sendable {
    public enum Verdict: String, Codable, Sendable, CaseIterable {
        case correct, partial, incorrect, unsure
    }
    public let verdict: Verdict
    public let comment: String
}
