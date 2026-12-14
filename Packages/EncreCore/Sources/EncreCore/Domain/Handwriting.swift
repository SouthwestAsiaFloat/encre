import Foundation

public struct HandwritingMatch: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let source: SourceLocation
    public let text: String
}

public struct HandwritingSearch: Sendable {
    public let matches: [HandwritingMatch]
    public let pendingPages: Int
    public let failedPages: Int
}

extension String {
    var searchKey: String {
        folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
