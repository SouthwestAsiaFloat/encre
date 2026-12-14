import Foundation

/// Keep the expensive text features of the last open notebook outside the writing actor.
/// Cached values describe content only. Grouping, manual decisions and locations always use
/// the supplied snapshot. A late invocation cannot publish anything to the store.
actor OutlineProjector {
    private var rule: String?
    private var book: Int64?
    private var input = [OutlinePage]()
    private var latest: NotebookOutline?
    private var plan = ChapterPlan()
    private var decoded = [Int64: (data: Data, digest: PageDigest?)]()

    /// Reuse only byte-identical records, including after a same-revision rebuild.
    /// IDs, page order, boundaries and navigation always come from the fresh rows.
    func decode(book: Int64, rows: [OutlineRecord]) -> [OutlinePage] {
        let decoder = JSONDecoder()
        var next = [Int64: (Data, PageDigest?)]()
        var result = rows.enumerated().map { index, row in
            let stamp = row.stamp
            var state = row.state
            var digest: PageDigest?
            if let data = row.data {
                do {
                    if let old = decoded[stamp.id], old.data == data {
                        digest = old.digest
                    } else {
                        digest = try decoder.decode(PageDigest?.self, from: data)
                    }
                    if digest == nil { state = .unreadable }
                    next[stamp.id] = (data, digest)
                } catch { state = .failed }
            }
            let source = digest.map { value in
                SourceLocation(
                    notebookID: book, notebookTitle: row.notebook, pageID: stamp.id, pageNumber: index + 1,
                    revision: stamp.revision, currentRevision: stamp.revision, region: value.anchor.region)
            }
            return OutlinePage(
                id: stamp.id, number: index + 1, revision: stamp.revision, state: state, digest: digest,
                isPDF: row.pdf, boundary: ChapterBoundary(rawValue: Int(stamp.boundary)) ?? .automatic,
                chapterName: stamp.title.isEmpty ? nil : stamp.title, source: source)
        }
        ChapterObservation.apply(rows, to: &result)
        decoded = next
        return result
    }

    private func prepare(book: Int64, rule: String) {
        if self.rule != rule || self.book != book {
            self.book = book
            self.rule = rule
            plan = ChapterPlan()
            latest = nil
            input = []
        }
    }

    func chapter(book: Int64, rule: String, pages: [OutlinePage], index: Int) -> [OutlinePage] {
        prepare(book: book, rule: rule)
        if let latest, input == pages, let match = latest.chapters.first(where: {
            $0.first.number <= index + 1 && $0.lastNumber > index
        }) {
            return match.pages
        }
        return OutlineTopics.chapter(at: index, in: pages, plan: &plan)
    }

    func build(book: Int64, rule: String, pages: [OutlinePage], full: Bool) -> NotebookOutline {
        prepare(book: book, rule: rule)
        if let latest, latest.includesUnmarked == full, pages == input {
            return latest
        }
        let result = OutlineTopics.build(
            book: book, pages: pages, includesUnmarked: full, plan: &plan, previous: latest)
        input = pages
        latest = result
        return result
    }
}

struct ChapterPlan {
    /// Only for recurring headings. Fresh source locations are attached on each read.
    var reduced = [Int64: (original: PageDigest, digest: PageDigest)]()

    private struct Features {
        let page: Int64
        let revision: Int64
        let digest: PageDigest
        let words: Set<String>
        let frequencies: [String: Double]

        init(_ page: OutlinePage, _ digest: PageDigest) {
            self.page = page.id
            revision = page.revision
            self.digest = digest
            words = Set(digest.keywords.map(\.searchKey))
            var counts = [String: Double]()
            for (index, line) in digest.excerpt.enumerated() {
                let weight = index == 0 ? 1.3 : 1
                for token in line.text.searchKey.split(whereSeparator: { !$0.isLetter }) {
                    if token.first?.unicodeScalars.first?.properties.isIdeographic == true {
                        for c in token { counts[String(c), default: 0] += weight * 0.55 }
                    } else if token.count > 2 {
                        counts[String(token), default: 0] += weight
                    }
                }
            }
            frequencies = counts
        }
    }

    private var cached = [Features?]()
    private(set) var strong = [Bool]()
    private(set) var rebuiltPages = 0
    private(set) var comparedPairs = 0

    mutating func boundaries(in pages: [OutlinePage]) -> Set<Int64> {
        rebuiltPages = 0
        comparedPairs = 0
        var next = [Features?]()
        var edges = [Bool]()
        var previousHit = false
        for (i, page) in pages.enumerated() {
            guard let digest = page.digest else {
                next.append(nil)
                edges.append(false)
                previousHit = false
                continue
            }
            let old = i < cached.count ? cached[i] : nil
            let hit = old?.page == page.id && old?.revision == page.revision && old?.digest == digest
            if !hit { rebuiltPages += 1 }
            if hit && previousHit {
                edges.append(strong[i])
            } else if let left = next.last.flatMap({ $0 }) {
                comparedPairs += 1
                edges.append(OutlineTopics.linked(left.digest, digest))
            } else {
                edges.append(false)
            }
            next.append(hit ? old : Features(page, digest))
            previousHit = hit
        }
        cached = next
        strong = edges

        // Missing or pending text is a real break in the available evidence.
        var starts = Set<Int64>()
        var run = [Features]()
        func finish(at end: Int) {
            guard run.count > 1 else { return }
            let links = Array(edges[(end - run.count)..<end])
            for index in Self.cuts(run, strong: links) { starts.insert(run[index].page) }
        }

        for (end, item) in next.enumerated() {
            if let item {
                run.append(item)
            } else {
                finish(at: end)
                run.removeAll(keepingCapacity: true)
            }
        }
        finish(at: next.count)
        return starts
    }

    private static func cuts(_ run: [Features], strong: [Bool]) -> Set<Int> {
        // Smooth the observed rate of strong adjacent links towards 1/2.
        // Short or strongly linked runs keep their local structure. Two otherwise
        // isolated pages can also corroborate one another with a single keyword.
        let rate = Double(3 + strong.filter { $0 }.count) / Double(6 + run.count - 1)
        var result = Set<Int>()
        if rate < 0.25, let vectors = Vectors(run) {
            result = vectors.starts()
        } else {
            var linked = strong
            for i in run.indices.dropFirst() where !run[i].words.isDisjoint(with: run[i - 1].words) {
                linked[i] = true
            }
            for i in run.indices.dropFirst() where !strong[i] {
                if !linked[i] || linked[i - 1] || (i + 1 < linked.count && linked[i + 1]) {
                    result.insert(i)
                }
            }
        }

        // A distinct display heading can start a new section even in a uniform vocabulary.
        // Compare actual source boxes, independent of the generated summary and language.
        let heights = run.compactMap { $0.digest.excerpt.first?.fragment.region.height }.sorted()
        if let median = heights.isEmpty ? nil : heights[heights.count / 2] {
            for i in run.indices.dropFirst() {
                let lines = run[i].digest.excerpt
                guard let heading = lines.first, lines.count > 1,
                    heading.fragment.region.y < 0.3,
                    heading.fragment.region.height > median * 1.25,
                    heading.text.searchKey != run[i - 1].digest.excerpt.first?.text.searchKey
                else { continue }
                result.insert(i)
            }
        }
        return result
    }

    /// TF-IDF over recurring source terms. Use sparse products to compute
    /// cosines after subtracting the book mean, without a page-by-page matrix.
    private struct Vectors {
        struct Row {
            let terms: [String: Double]
            let center: Double
            let length: Double
        }

        let rows: [Row]
        let centerSquared: Double

        init?(_ run: [Features]) {
            var counts = [String: Int]()
            for page in run {
                for key in page.frequencies.keys { counts[key, default: 0] += 1 }
            }
            let n = Double(run.count)
            let idf = counts.filter { $0.value > 1 }.mapValues { log((n + 1) / Double($0)) }
            guard !idf.isEmpty else { return nil }
            var average = [String: Double]()
            let normalized = run.map { page in
                var terms = [String: Double]()
                var sum = 0.0
                for key in page.frequencies.keys.sorted() {
                    guard let rarity = idf[key], let count = page.frequencies[key] else { continue }
                    let value = sqrt(count) * rarity
                    terms[key] = value
                    sum += value * value
                }
                let unit = terms.mapValues { $0 / sqrt(sum) }
                for (key, value) in unit { average[key, default: 0] += value / n }
                return unit
            }
            let squared = average.keys.sorted().reduce(0.0) { $0 + pow(average[$1] ?? 0, 2) }
            centerSquared = squared
            rows = normalized.map { terms in
                let center = terms.keys.sorted().reduce(0.0) {
                    $0 + (terms[$1] ?? 0) * (average[$1] ?? 0)
                }
                let norm = sqrt(max(0, (terms.isEmpty ? 0 : 1) - 2 * center + squared))
                return Row(terms: terms, center: center, length: norm)
            }
        }

        func starts() -> Set<Int> {
            // Prefix optimum over all possible last sections up to the working window.
            // mass[i] is the sum of pair similarities inside i..<end. Accumulate the
            // new row backwards, so adding a page never rescans earlier pairs.
            var best = [Double](repeating: -.infinity, count: rows.count + 1)
            var previous = [Int](repeating: 0, count: best.count)
            var mass = [Double](repeating: 0, count: rows.count)
            best[0] = 0
            for (j, last) in rows.enumerated() {
                let end = j + 1
                let keys = last.terms.keys.sorted()
                var sum = 0.0
                for start in (max(0, end - 40)..<end).reversed() {
                    if start < j {
                        let other = rows[start]
                        let length = last.length * other.length
                        if length > 1e-12 {
                            var product = 0.0
                            for key in keys {
                                if let value = other.terms[key] {
                                    product += value * (last.terms[key] ?? 0)
                                }
                            }
                            sum += (product - last.center - other.center + centerSquared) / length
                        }
                    }
                    mass[start] += sum
                    let size = Double(end - start)
                    // Section cost suppresses fragments. The convex term prevents
                    // collapsing an entire low-overlap notebook into one section.
                    let score = best[start] + mass[start] / size - 0.5 - 0.005 * size * size
                    if score > best[end] {
                        best[end] = score
                        previous[end] = start
                    }
                }
            }
            var result = Set<Int>()
            var cursor = rows.count
            while previous[cursor] > 0 {
                cursor = previous[cursor]
                result.insert(cursor)
            }
            return result
        }
    }
}
