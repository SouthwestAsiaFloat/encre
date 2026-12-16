import Foundation

/// PDF page numbers are one-based within the immutable source, not positions in the notebook.
public struct DocumentIndex: Codable, Sendable, Equatable {
    public struct Entry: Codable, Equatable, Sendable {
        public let page: Int
        public let title: String
        public let depth: Int

        public init(page: Int, title: String, depth: Int = 0) {
            self.page = page
            self.title = title
            self.depth = depth
        }
    }

    public enum Evidence: String, Codable, Sendable {
        case printed, bookmark, heading, reviewed
    }

    public struct Chapter: Codable, Sendable, Equatable {
        public let start: Int
        public let end: Int
        public let title: String
        public let evidence: Evidence
        public let sections: [Entry]
    }

    public let count: Int
    public let chapters: [Chapter]
    /// Missing in older archives and in confirmed navigation-based plans.
    var fromExcerpts: Bool?

    public func chapter(at page: Int) -> Chapter? {
        var lo = 0, hi = chapters.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if chapters[mid].end < page { lo = mid + 1 } else { hi = mid }
        }
        guard lo < chapters.count, chapters[lo].start <= page else { return nil }
        return chapters[lo]
    }

    func valid() -> Bool {
        guard count > 0, !chapters.isEmpty else { return false }
        var prior: Int?
        for c in chapters {
            guard c.start >= 1, c.start <= c.end, c.end <= count, prior.map({ c.start - 1 == $0 }) ?? true,
                  Self.validTitle(c.title) else { return false }
            var last = c.start
            for child in c.sections {
                guard child.page >= last, child.page <= c.end, (1...12).contains(child.depth),
                      Self.validTitle(child.title) else { return false }
                last = child.page
            }
            prior = c.end
        }
        return true
    }

    static func validTitle(_ s: String) -> Bool {
        (1...240).contains(s.count) && !s.contains(where: \.isNewline)
            && s.contains(where: \.isLetter) && s.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}

public struct DocumentPage: Sendable {
    public let lines: [String]
    /// A display heading detected from glyph heights. Never an externally supplied chapter label.
    public let display: String?
    public let scanned: Bool
    public var hasText: Bool { lines.contains { !$0.allSatisfy(\.isWhitespace) } }

    public init(lines: [String], display: String? = nil, scanned: Bool = false) {
        self.lines = lines
        self.display = display
        self.scanned = scanned
    }
}

/// Extracted once on the device. Do not serialize source pages or send them as model history.
public struct DocumentSource: Sendable {
    public let pages: [DocumentPage]
    public let bookmarks: [DocumentIndex.Entry]

    public init(pages: [DocumentPage], bookmarks: [DocumentIndex.Entry] = []) {
        self.pages = pages
        self.bookmarks = bookmarks
    }
}
