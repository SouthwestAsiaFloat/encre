import Foundation

/// A snapshot of the current book. Only real, locatable lines contribute terms.
/// All offsets refer to the same ordered pages used to build this projection.
struct Concordance: Sendable {
    struct Mention: Sendable {
        let text: String
        let line: Int
        var repeated = false
    }

    struct Entry: Sendable {
        let lines: [String]
        let keywords: Set<String>
        let anchors: OutlineTopics.Terms?
        let terms: [String: Mention]

        init(_ page: OutlinePage) {
            guard let digest = page.digest, page.state == .ready else {
                anchors = nil
                lines = []
                terms = [:]
                keywords = []
                return
            }
            anchors = OutlineTopics.Terms(digest)
            lines = digest.evidence.map { $0.text.searchKey }
            keywords = Set(digest.keywords.map(\.searchKey))
            var words = [String: Mention]()
            for (index, line) in digest.evidence.enumerated() {
                func add(_ key: String, original: String) {
                    if words[key] == nil {
                        words[key] = Mention(text: original, line: index)
                    } else {
                        words[key]?.repeated = true
                    }
                }
                var word = ""
                var previous = ""
                for c in line.text + " " {
                    let ideograph = c.unicodeScalars.first?.properties.isIdeographic == true
                    if (c.isLetter || c.isNumber) && !ideograph {
                        word.append(c)
                    } else if !word.isEmpty {
                        if (3...40).contains(word.count), word.contains(where: \.isLetter) {
                            let key = OutlineTopics.matchKey(word, scanned: line.origin == .scan)
                            if !OutlineTopics.common.contains(key) { add(key, original: word) }
                        }
                        word = ""
                    }
                    if ideograph {
                        let text = String(c)
                        add(text, original: text)
                        if !previous.isEmpty { add(previous + text, original: previous + text) }
                        previous = text
                    } else {
                        previous = ""
                    }
                }
            }
            terms = words
        }
    }

    let entries: [Entry]
    private let weights: [String: Double]

    private let anchored: Set<Int>
    private let expressions: [Expression]

    init(pages: [OutlinePage], edges: [Bool], previous: NotebookOutline?) {
        entries = pages.enumerated().map { i, page in
            if let previous, previous.pages.indices.contains(i) {
                let old = previous.pages[i]
                if old.id == page.id && old.revision == page.revision && old.state == page.state
                    && old.digest == page.digest
                {
                    return previous.index.entries[i]
                }
            }
            return Entry(page)
        }
        anchored = Set(edges.indices.filter { edges[$0] }.flatMap { [$0 - 1, $0] })
        expressions = Self.expressions(in: entries)
        var df = [String: Int]()
        var count = 0
        for entry in entries where !entry.lines.isEmpty {
            count += 1
            for key in entry.terms.keys { df[key, default: 0] += 1 }
        }
        // Normalize IDF against a term occurring on exactly two pages.
        // Smoothing keeps a small book with repeated headings comparable.
        let n = Double(count + 4)
        weights = df.filter { $0.value > 1 }.mapValues { log(n / Double($0)) / log(n / 2) }
    }

    /// A short comparison written by the author can connect two expressions
    /// without a common word. Keep the defining line. Never chain comparisons.
    private struct Expression: Sendable {
        let page: Int
        let line: Int
        let left: String
        let right: String

        init?(_ text: String, page: Int, line: Int) {
            guard text.count <= 65 else { return nil }
            let parts: [Substring]
            if text.last == ")" || text.last == "）" {
                parts = text.dropLast().split(whereSeparator: { $0 == "(" || $0 == "（" })
            } else {
                parts = text.split(whereSeparator: { "=＝≈".contains($0) })
            }
            let values = parts.map { $0.trimmingCharacters(in: .whitespaces) }
            guard values.count == 2, values[0] != values[1],
                values.allSatisfy({ value in
                    let minimum = value.unicodeScalars.contains { $0.properties.isIdeographic } ? 2 : 3
                    return (minimum...30).contains(value.count) && value.split(separator: " ").count <= 4
                        && value.allSatisfy { $0.isLetter || $0 == " " || $0 == "-" }
                        && !OutlineTopics.common.contains(value)
                })
            else { return nil }
            self.page = page
            self.line = line
            left = values[0]
            right = values[1]
        }
    }

    private static func expressions(in entries: [Entry]) -> [Expression] {
        var result = [Expression]()
        for (i, entry) in entries.enumerated() {
            for (j, line) in entry.lines.enumerated() {
                if let expression = Expression(line, page: i, line: j) { result.append(expression) }
            }
        }
        return result
    }

    struct Match {
        let score: Double
        let terms: [String]
        let left: Int
        let right: Int
        let reason: RelatedPage.Reason
        let reference: RelatedPage.Expression?
    }

    /// Source and destination share the same score and decision. Compare
    /// in stable order, since both the display and the cutoff must be deterministic.
    func compare(_ i: Int, _ j: Int, nearby: Bool, threshold: Double = 1.2) -> Match? {
        let a = entries[i]
        let b = entries[j]
        guard let first = a.anchors, let second = b.anchors else { return nil }
        let smaller = a.terms.count < b.terms.count ? a.terms : b.terms
        let larger = a.terms.count < b.terms.count ? b.terms : a.terms
        let keys = smaller.keys.filter { larger[$0] != nil }.sorted()
        guard !keys.isEmpty else { return nil }
        var chars = 0.0
        var pairs = 0.0
        var words = 0.0
        var bestChar = 0.0
        var terms = [(key: String, score: Double)]()
        var titleWord = false
        var longTitle = false
        var wordCount = 0
        for key in keys {
            guard let x = a.terms[key], let y = b.terms[key], let weight = weights[key] else { continue }
            let emphasis = x.repeated || y.repeated ? 1.2 : 1.0
            let k = key.count
            let score: Double
            switch k {
            case 1:
                score = pow(weight, 2.5) * emphasis
                chars += score
                bestChar = max(score, bestChar)
            case 2:
                let hit = a.keywords.contains(key) || b.keywords.contains(key)
                score = pow(weight, 1.5) * emphasis * (hit ? 1.15 : 0.65)
                pairs += score
            default:
                score = pow(weight, 1.5) * emphasis * min(1.35, Double(k) / 6.0)
                words += score
                wordCount += 1
                if x.line == 0 && y.line == 0 {
                    titleWord = true
                    longTitle = k >= 10
                }
            }
            terms.append((key, k == 1 ? score * 0.25 : score))
        }

        // A single coincident heading in two passages is poor evidence of sense.
        // Short heading-only notes have no other context to corroborate it.
        let terse = a.lines.count == 1 && b.lines.count == 1
        if titleWord && wordCount == 1 && !terse && !longTitle && pairs < 0.6 && chars < 1.5 {
            return nil
        }
        let length = Double(max(1, a.terms.count)) * Double(max(1, b.terms.count))
        let scale = min(1.12, pow(1100 / length, 0.18))
        let score = (0.36 * chars + 0.70 * pairs + words) * scale
        let strong = (wordCount > 0 || pairs > 0) && !OutlineTopics.shared(first, second).isEmpty
        let contextual = nearby && (bestChar > 0.46 || pairs > 0.3 || words > 0.7)
        // Require more corroboration if both already have strong local context.
        let anchoredPair = anchored.contains(i) && anchored.contains(j)
        let direct = strong || (score >= (anchoredPair ? 2 : threshold) && (pairs > 0 || words >= 0.5))
        guard direct || (contextual && !anchoredPair) else { return nil }

        terms.sort { $0.score > $1.score }
        guard let best = terms.first?.key, let left = a.terms[best], let right = b.terms[best] else {
            return nil
        }
        var labels = [String]()
        for (term, _) in terms where term.count > 1 || labels.isEmpty {
            guard let x = a.terms[term], let y = b.terms[term], x.line == left.line, y.line == right.line
            else { continue }
            if term.count == 2 {
                let phrase = Self.phrase(term, in: a.lines[left.line], and: b.lines[right.line])
                if !labels.contains(where: { $0.contains(term) }) { labels.append(phrase) }
            } else {
                labels.append(x.text == y.text ? x.text : "\(x.text) / \(y.text)")
            }
            if labels.count == 3 { break }
        }
        return Match(
            score: score, terms: labels, left: left.line, right: right.line,
            reason: direct ? .shared : .nearby, reference: nil)
    }

    // Show a contiguous phrase for overlapping ideographic bigrams.
    private static func phrase(_ term: String, in lhs: String, and rhs: String) -> String {
        guard let match = lhs.range(of: term) else { return term }
        var text = term
        for c in lhs[..<match.lowerBound].reversed() {
            guard text.count < 12, c.unicodeScalars.first?.properties.isIdeographic == true,
                rhs.contains(String(c) + text)
            else { break }
            text = String(c) + text
        }
        for c in lhs[match.upperBound...] {
            guard text.count < 12, c.unicodeScalars.first?.properties.isIdeographic == true,
                rhs.contains(text + String(c))
            else { break }
            text.append(c)
        }
        return text
    }

    private func comparisons(from i: Int, pages: [OutlinePage]) -> [Int: Match] {
        var found = [Int: Match]()
        for pair in expressions {
            if Task.isCancelled { return [:] }
            guard let line = pages[pair.page].digest?.evidence[pair.line],
                pages[pair.page].location(of: line) != nil
            else { continue }
            for (x, y) in [(pair.left, pair.right), (pair.right, pair.left)] {
                guard let left = entries[i].lines.firstIndex(where: { OutlineTopics.contains(x, in: $0) })
                else { continue }
                for (j, entry) in entries.enumerated() where i != j && found[j] == nil {
                    guard let right = entry.lines.firstIndex(where: { OutlineTopics.contains(y, in: $0) })
                    else { continue }
                    found[j] = Match(
                        score: 2, terms: [x, y], left: left, right: right, reason: .expression,
                        reference: .init(page: pages[pair.page], line: line))
                }
            }
        }
        return found
    }

    func links(from i: Int, in outline: NotebookOutline) -> [RelatedPage] {
        let pages = outline.pages
        let source = pages[i]
        let alternatives = comparisons(from: i, pages: pages)
        var hits = [(link: RelatedPage, score: Double)]()
        for (j, page) in pages.enumerated() where i != j && page.state == .ready {
            if Task.isCancelled { return [] }
            let link: RelatedPage
            let strength: Double
            if let x = outline.reading?.matches[source.number], let y = outline.reading?.matches[page.number]
            {
                guard x.reference == y.reference else { continue }
                link = RelatedPage(
                    page: page, terms: [y.title], evidence: y.line, reason: .deepSeek, sourceEvidence: x.line,
                    expression: nil)
                strength = .infinity
            } else {
                let nearby = abs(i - j) == 1 && !outline.localStarts.contains(pages[max(i, j)].id)
                guard let match = alternatives[j] ?? compare(i, j, nearby: nearby),
                    let left = source.digest?.evidence[match.left],
                    let right = page.digest?.evidence[match.right]
                else { continue }
                link = RelatedPage(
                    page: page, terms: match.terms, evidence: right, reason: match.reason,
                    sourceEvidence: left, expression: match.reference)
                strength = match.reason == .nearby ? 0 : match.score
            }
            guard source.location(of: link.sourceEvidence)?.notebookID == outline.notebookID,
                let evidence = link.evidence, page.location(of: evidence)?.notebookID == outline.notebookID
            else { continue }
            hits.append((link, strength))
        }
        return hits.sorted {
            $0.score == $1.score ? $0.link.page.number < $1.link.page.number : $0.score > $1.score
        }.map(\.link)
    }
}
