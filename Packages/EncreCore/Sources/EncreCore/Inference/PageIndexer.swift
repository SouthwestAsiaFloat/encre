import Foundation

/// The app may suggest a short description. A quote is required to bind it to one supplied line.
public struct OutlineSuggestion: Sendable {
    let title: String
    let summary: String
    let quote: String
    let keywords: [String]

    public init(title: String, summary: String, quote: String, keywords: [String]) {
        self.title = title
        self.summary = summary
        self.quote = quote
        self.keywords = keywords
    }
}

public struct PageIndexer: Sendable {
    let version: String
    let suggest: @Sendable ([String]) async throws -> OutlineSuggestion?

    public init(
        version: String = "local",
        suggest: @escaping @Sendable ([String]) async throws -> OutlineSuggestion? = { _ in nil }
    ) {
        self.version = version
        self.suggest = suggest
    }

    private typealias Line = OutlineLine

    /// Extractive indexing is also the fallback for unavailable, truncated or ungrounded model responses.
    func digest(ink: [Fragment], printLayout: PrintLayout?) async -> PageDigest? {
        var lines = [Line]()
        var seen = Set<String>()
        func add(_ fragments: [Fragment], origin: PageDigest.Origin) {
            for part in fragments {
                let value = Self.clean(part.text)
                guard value.contains(where: \.isLetter), seen.insert(value.searchKey).inserted else {
                    continue
                }
                lines.append(
                    Line(fragment: Fragment(String(value.prefix(300)), at: part.region), origin: origin))
            }
        }
        if let printLayout {
            add(MarkGrouping(printLayout).printedLines, origin: printLayout.scanned ? .scan : .pdf)
        }
        // Ignore numbered furniture at the outer edge of a printed page. Keep a lone line,
        // a numbered topic in the body, and handwritten headings regardless of position.
        if lines.count > 1 {
            let content = lines.filter { line in
                let box = line.fragment.region
                guard box.y < 0.065 || box.y > 0.92 else { return true }
                let parts = line.text.split(whereSeparator: \.isWhitespace)
                return !OutlineTopics.isRunningHeader(line.text)
                    && ![parts.first, parts.last].compactMap { $0 }.contains { $0.allSatisfy(\.isNumber) }
            }
            if !content.isEmpty {
                lines = content
                seen = Set(lines.map { $0.text.searchKey })
            }
        }
        let printed = lines.count
        add(ink, origin: .ink)
        guard !lines.isEmpty else { return nil }

        // Prefer a prominent early heading over a running page number or a small header in the margin.
        let candidates = lines.prefix(min(printed > 0 ? printed : lines.count, 12))
        let heading = candidates.enumerated().max { a, b in
            Self.prominence(a.element, rank: a.offset) < Self.prominence(b.element, rank: b.offset)
        }!.element
        let annotations = printed > 0 ? Set(lines.dropFirst(printed).map(\.text)) : []
        let terms = OutlineTopics.keywords(
            heading: heading.text, lines: lines.map(\.text), annotations: annotations)
        let supporting = lines.filter {
            $0.text != heading.text && !OutlineTopics.isRunningHeader($0.text)
        }
        let firstInk = supporting.first { $0.origin == .ink && printed > 0 }
        let body =
            supporting.first {
                Self.isExcerpt($0.text) && $0.fragment.region.y >= heading.fragment.region.y
                    && (printed == 0
                        || ($0.origin != .ink && abs($0.fragment.region.x - heading.fragment.region.x) < 0.22))
            } ?? supporting.first { Self.isExcerpt($0.text) } ?? supporting.first
        var examples = [String]()
        for entry in [body, firstInk].compactMap({ $0 }) where !examples.contains(entry.text) {
            examples.append(Self.abbreviate(entry.text, limit: firstInk == nil ? 145 : 90))
        }

        // Preserve a small set of actual spans for navigation and optional cross-page reading.
        // A model paraphrase must never be presented as a source line.
        func evidence(_ keywords: [String], anchor: Line) -> [Line] {
            var result = [heading]
            for line in [body, firstInk, anchor].compactMap({ $0 }) where !result.contains(line) {
                result.append(line)
            }
            for word in keywords {
                let key = word.searchKey
                if result.contains(where: { OutlineTopics.contains(key, in: $0.text.searchKey) }) {
                    continue
                }
                if let line = lines.first(where: { OutlineTopics.contains(key, in: $0.text.searchKey) }) {
                    result.append(line)
                }
            }
            return result
        }

        // Keep the original excerpt order and its locations, including margin ink.
        // Bound local storage even for long scans. No extra text goes to suggest().
        func searchable(_ digest: PageDigest) -> PageDigest {
            var selected = digest.evidence
            var included = Set(selected.map(\.text))
            var remaining = 8000
            for line in lines where included.insert(line.text).inserted {
                guard selected.count < 80, line.text.count <= remaining else { break }
                selected.append(line)
                remaining -= line.text.count
            }
            guard selected.count > digest.evidence.count else { return digest }
            return PageDigest(
                title: digest.title, summary: digest.summary, keywords: digest.keywords,
                anchor: digest.anchor, origin: digest.origin, modelAssisted: digest.modelAssisted,
                evidence: selected, excerptCount: digest.evidence.count)
        }

        // Include ink even when a dense scan exhausts the excerpt budget.
        var input = [heading]
        var size = heading.text.count
        let material =
            lines.dropFirst(printed).prefix(5) + lines.prefix(printed > 0 ? printed : lines.count)
        for line in material where !input.contains(where: { $0.text == line.text }) {
            guard size + line.text.count <= 2200, input.count < 40 else { break }
            input.append(line)
            size += line.text.count
        }
        if let value = try? await suggest(input.map(\.text)) {
            let quote = Self.clean(value.quote)
            let title = Self.clean(value.title)
            let summary = Self.clean(value.summary)
            let sources = input.map { $0.text.searchKey }
            let keys = value.keywords.map(Self.clean).filter { key in
                (2...32).contains(key.count) && key.contains(where: \.isLetter)
                    && sources.contains { OutlineTopics.contains(key.searchKey, in: $0) }
            }
            if (2...56).contains(title.count), (3...200).contains(summary.count), !keys.isEmpty,
                !quote.isEmpty, let source = input.first(where: { $0.text == quote })
            {
                let keywords = OutlineTopics.unique(keys + terms, limit: 12)
                return searchable(
                    PageDigest(
                        title: title, summary: summary, keywords: keywords,
                        anchor: source.fragment, origin: source.origin, modelAssisted: true,
                        evidence: evidence(keywords, anchor: source)))
            }
        }
        return searchable(
            PageDigest(
                title: Self.abbreviate(heading.text, limit: 46),
                summary: Self.abbreviate(
                    examples.isEmpty ? heading.text : examples.joined(separator: " · "), limit: 145),
                keywords: terms, anchor: heading.fragment, origin: heading.origin, modelAssisted: false,
                evidence: evidence(terms, anchor: heading)))
    }

    private static func isExcerpt(_ text: String) -> Bool {
        text.count >= 9
            && (text.contains(" ") || text.unicodeScalars.contains { $0.properties.isIdeographic })
    }

    private static func prominence(_ line: Line, rank: Int) -> Double {
        let box = line.fragment.region
        let length = line.text.count
        let penalty =
            (length < 3 ? 1.3 : 0) + (length > 48 ? 1.0 : 0)
            + (OutlineTopics.isRunningHeader(line.text) ? 3.0 : 0)
        return min(2.5, box.height * 65) - Double(rank) * 0.18 - min(1.0, box.y) - penalty
    }

    static func clean(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0 == "\0" }).joined(separator: " ")
    }

    static func abbreviate(_ text: String, limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }
}
