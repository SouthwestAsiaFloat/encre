import Foundation

public struct OutlineVersion: Sendable {
    var chapterRule: String { "chapters-1/" + rule + (handwriting == nil ? "/" + (chapterInk ?? "") : "") }
    let rule: String
    let handwriting: String?
    let chapterInk: String?

    init(indexer: PageIndexer, parser: Int64?, handwriting: String?, studyRule: String? = nil) {
        self.chapterInk = handwriting ?? studyRule
        self.handwriting = handwriting
        self.rule = "outline-3/\(indexer.version)/\(parser ?? 0)/\(handwriting ?? "no-ink")"
    }
}

/// A page is the unit of invalidation. A chapter is a projection of adjacent pages, never a range of database IDs.
public struct PageDigest: Codable, Equatable, Sendable {
    public enum Origin: String, Codable, Sendable { case ink, pdf, scan }

    public let title: String
    public let summary: String
    public let keywords: [String]
    public let anchor: Fragment
    public let origin: Origin
    public let modelAssisted: Bool
    /// Original lines only. The Build 7 excerpt comes first, then local search material.
    public let evidence: [OutlineLine]

    // Old rows only have an excerpt. Extra lines must not change chapter planning
    // or the text offered for an optional cloud preview.
    var excerptCount: Int? = nil
    var excerpt: ArraySlice<OutlineLine> { evidence.prefix(max(0, excerptCount ?? evidence.count)) }
}

public struct OutlineLine: Codable, Equatable, Sendable {
    public let fragment: Fragment
    public let origin: PageDigest.Origin
    public var text: String { fragment.text }
}

public enum ChapterBoundary: Int, Sendable {
    case automatic = 0
    case start = 1
    case join = -1
}

public struct OutlinePage: Identifiable, Equatable, Sendable {
    public enum State: Sendable, Equatable {
        case ready, empty, unreadable, unsupported, sample, excluded, processing, failed
    }

    public let id: Int64
    public let number: Int
    public let revision: Int64
    public let state: State
    public let digest: PageDigest?
    public let isPDF: Bool
    public let boundary: ChapterBoundary
    public let chapterName: String?
    public let source: SourceLocation?
    var insight: ChapterInsight?

    public func matchingLine(_ query: String) -> OutlineLine? {
        let key = query.searchKey
        guard !key.isEmpty else { return nil }
        return digest?.evidence.first { $0.text.searchKey.contains(key) }
    }

    public func location(of line: OutlineLine) -> SourceLocation? {
        guard let source, source.pageID == id, source.pageNumber == number,
            source.revision == revision, source.isCurrent, digest?.evidence.contains(line) == true
        else { return nil }
        return source.locating(line.fragment.region)
    }
}

public struct NotebookChapter: Identifiable, Equatable, Sendable {
    public var id: Int64 { first.id }
    public let title: String
    public let first: OutlinePage
    public let pages: [OutlinePage]
    public var lastNumber: Int { pages.last?.number ?? first.number }
    /// An interior page for the collapsed view. The UI displays its original heading.
    public let example: OutlinePage?
}

public struct RelatedPage: Identifiable, Equatable, Sendable {
    public var id: Int64 { page.id }
    public let page: OutlinePage
    public let terms: [String]
    public let evidence: OutlineLine?
    public enum Reason: Sendable { case shared, nearby, expression, deepSeek }
    public let reason: Reason
    public var viaDeepSeek: Bool { reason == .deepSeek }
    public let sourceEvidence: OutlineLine
    public let expression: Expression?

    public struct Expression: Equatable, Sendable {
        public let page: OutlinePage
        public let line: OutlineLine
    }
}

public struct NotebookOutline: Sendable {
    public let notebookID: Int64
    public let pages: [OutlinePage]
    public let chapters: [NotebookChapter]
    public let topics: [String]
    public let includesUnmarked: Bool
    public let reading: DeepSeekReading?
    let localStarts: Set<Int64>
    let index: Concordance

    /// A reading is a transient projection. Never overwrite the on-device index.
    public func applying(_ suggestion: DeepSeekReading?) -> NotebookOutline {
        let current = suggestion.flatMap { $0.selection.isCurrent(in: self) ? $0 : nil }
        if reading == nil && current == nil { return self }
        return OutlineTopics.project(
            book: notebookID, pages: pages, includesUnmarked: includesUnmarked,
            starts: localStarts, reading: current, index: index)
    }

    public func related(to page: OutlinePage) -> [RelatedPage] {
        guard let i = pages.firstIndex(of: page), page.state == .ready else { return [] }
        return index.links(from: i, in: self)
    }

    public func matching(_ query: String) -> [OutlinePage] {
        search(query).map(\.page)
    }
}
