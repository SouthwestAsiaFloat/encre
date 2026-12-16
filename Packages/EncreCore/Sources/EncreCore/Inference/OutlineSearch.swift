import Foundation

public struct OutlineHit: Identifiable, Sendable {
    public enum Kind: Equatable, Sendable {
        case original, description, partial
        case related(from: Int, terms: [String])
        case adjacent(to: Int)
    }

    public var id: Int64 { page.id }
    public let page: OutlinePage
    public let line: OutlineLine?
    public let kind: Kind
}

extension NotebookOutline {
    /// The UI and the evaluator use the same ranking, including context.
    public func search(_ query: String) -> [OutlineHit] {
        let key = query.searchKey
        guard !key.isEmpty else {
            return pages.map { OutlineHit(page: $0, line: nil, kind: .description) }
        }
        var exact = [(hit: OutlineHit, count: Int)]()
        var context = [OutlineHit]()
        var seen = Set<Int64>()
        var offset = 0
        for chapter in chapters {
            if Task.isCancelled { return [] }
            let named = chapter.title.searchKey.contains(key)
            for page in chapter.pages {
                defer { offset += 1 }
                let lines = index.entries[offset].lines
                let positions = lines.indices.filter { lines[$0].contains(key) }
                if let first = positions.first, let line = page.digest?.evidence[first] {
                    exact.append((OutlineHit(page: page, line: line, kind: .original), positions.count))
                } else if named || page.inkTopics.contains(where: { $0.title.searchKey.contains(key) })
                    || reading?.matches[page.number]?.title.searchKey.contains(key) == true
                    || page.digest.map({
                        ([$0.title, $0.summary] + $0.keywords).contains { $0.searchKey.contains(key) }
                    }) == true
                {
                    context.append(
                        OutlineHit(page: page, line: reading?.matches[page.number]?.line, kind: .description))
                } else {
                    continue
                }
                seen.insert(page.id)
            }
        }
        var hits = exact.sorted { $0.count > $1.count }.map(\.hit)
        hits.append(contentsOf: context)
        if hits.isEmpty {
            hits = partialMatches(key)
            seen = Set(hits.map(\.id))
        }

        // Expand a small set of direct hits once. Labels preserve the distinction
        // between a literal hit and a page offered solely to check the context.
        let seeds = hits.filter { $0.kind == .original || $0.kind == .partial }
        guard seeds.count <= 4,
            !chapters.contains(where: {
                $0.title.searchKey == key
                    && ($0.first.chapterName != nil || reading?.matches[$0.first.number] != nil)
            })
        else { return hits }
        var extra = [OutlineHit]()
        for seed in seeds {
            for link in related(to: seed.page) where seen.insert(link.id).inserted {
                extra.append(
                    OutlineHit(
                        page: link.page, line: link.evidence,
                        kind: .related(from: seed.page.number, terms: link.terms)))
                if extra.count == 4 { return hits + extra }
            }
        }
        for seed in seeds where (seed.page.digest?.evidence.count ?? 0) > 1 {
            guard let chapter = chapters.first(where: { $0.pages.contains(where: { $0.id == seed.id }) }),
                let i = chapter.pages.firstIndex(where: { $0.id == seed.id })
            else { continue }
            for j in [i - 1, i + 1] where chapter.pages.indices.contains(j) {
                let page = chapter.pages[j]
                guard let line = page.digest?.evidence.first, page.location(of: line) != nil,
                    seen.insert(page.id).inserted
                else { continue }
                extra.append(OutlineHit(page: page, line: line, kind: .adjacent(to: seed.page.number)))
                if extra.count == 4 { return hits + extra }
            }
        }
        return hits + extra
    }

    /// Fall back to recognizable pieces only if there was no literal match.
    /// Require a whole word or consecutive ideographs, never an isolated letter.
    private func partialMatches(_ key: String) -> [OutlineHit] {
        var parts = Set<String>()
        for word in key.prefix(120).split(whereSeparator: { !$0.isLetter }) {
            if word.first?.unicodeScalars.first?.properties.isIdeographic == true {
                for (a, b) in zip(word, word.dropFirst()) { parts.insert(String([a, b])) }
            } else if word.count >= 3 && !OutlineTopics.common.contains(String(word)) {
                parts.insert(OutlineTopics.matchKey(String(word), scanned: false))
            }
        }
        guard !parts.isEmpty else { return [] }
        var matches = [(OutlineHit, Int)]()
        for (i, entry) in index.entries.enumerated() {
            var votes = [Int: Int]()
            for part in parts {
                if let mention = entry.terms[part] { votes[mention.line, default: 0] += 1 }
            }
            let count = votes.values.reduce(0, +)
            guard count * 3 >= parts.count, let best = votes.values.max(),
                let j = votes.keys.filter({ votes[$0] == best }).min(),
                let line = pages[i].digest?.evidence[j]
            else { continue }
            matches.append((OutlineHit(page: pages[i], line: line, kind: .partial), count))
        }
        return matches.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
