import Foundation

public enum GenerationMethod: String, Codable, Sendable {
    case sample, cloze, pairing, device, manual, edited, qwen, deepSeek, gemini, hydrogen
}

public struct Fragment: Codable, Equatable, Sendable {
    public let text: String
    public let region: PageRegion

    public init(_ text: String, at region: PageRegion) {
        self.text = text
        self.region = region
    }
}

public struct PrintLayout: Codable, Sendable {
    public let words: [Fragment]
    public let scanned: Bool

    public init(words: [Fragment], scanned: Bool) {
        self.words = words
        self.scanned = scanned
    }
}

/// All spans share the question's page and verified revision. A manually attached line has its own location.
public struct Evidence: Codable, Equatable, Sendable {
    struct Trace: Codable, Equatable, Sendable {
        let hash: Data
        let count: Int
    }
    // Only study_segments carry this local digest. Never include it in a model prompt.
    var trace: Trace?
    public enum Origin: String, Codable, Sendable { case handwriting, pdf, ocr }
    public let origin: Origin
    public var focus: Fragment
    public let line: [Fragment]
    public let context: String
    public let note: Fragment?
    public var excerpt: String { line.isEmpty ? focus.text : line.map(\.text).joined(separator: " ") }
}

public struct ModelProposal: Sendable {
    public let question: String
    public let answer: String
    public let quote: String

    public init(question: String, answer: String, quote: String) {
        self.question = question
        self.answer = answer
        self.quote = quote
    }
}

public struct LearningEngine: Sendable {
    let access: LessonAccess?
    let lesson: IncrementalModel?
    let parser: Int64
    let geometry: @Sendable (Data) throws -> HandwritingPage
    let read: @Sendable (Data, Int) async throws -> PrintLayout
    let propose: @Sendable (Evidence) async throws -> ModelProposal?

    public init(
        parser: Int64, geometry: @escaping @Sendable (Data) throws -> HandwritingPage,
        read: @escaping @Sendable (Data, Int) async throws -> PrintLayout,
        lesson: IncrementalModel? = nil, access: LessonAccess? = nil,
        propose: @escaping @Sendable (Evidence) async throws -> ModelProposal?
    ) {
        self.access = access
        self.lesson = lesson
        self.parser = parser
        self.geometry = geometry
        self.read = read
        self.propose = propose
    }
}
