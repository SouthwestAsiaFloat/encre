import Foundation

/// The adapter supplies an engine/language version and decodes only committed drawing bytes.
public struct HandwritingIndexer: Sendable {
    public let rule: String
    let studyOnly: Bool
    let prepare: @Sendable (Data) throws -> HandwritingPage

    public init(version: String, studyOnly: Bool = false, prepare: @escaping @Sendable (Data) throws -> HandwritingPage) {
        rule = "lines-1/" + version
        self.studyOnly = studyOnly
        self.prepare = prepare
    }
}

struct RecognizedLine: Sendable {
    let line: InkLine
    let text: String
}
