import Foundation

/// Derived sections and cross-references only use the current notebook's short page records.
/// Repeated headings are identified at book level. Chapter planning and cross-references are independent.
enum OutlineTopics {
    static let common: Set<String> = [
        "the", "and", "with", "from", "that", "this", "you", "are", "for", "your", "not", "was",
        "page", "chapter", "section", "notes", "unit", "example", "exercise", "lesson",
        "pour", "sur", "avec", "par", "dans", "une", "les", "des", "est", "qui", "que", "pas",
        "vous", "nous", "ils", "elle", "elles", "aux", "ses", "mes", "leur", "cette", "ces",
        "comme", "sont", "ici", "plus", "mais", "aussi", "tout", "tous", "quand", "puis",
        "chapitre", "exemple", "exercice", "lecon", "unite", "vocabulaire", "n.m", "n.f", "adj",
        "表示", "那个", "下面", "然后", "因为", "所以", "或者", "注意", "单元",
        "内容", "可以", "学习", "笔记", "章节", "例子", "例如", "练习", "问题", "使用", "一个", "就是", "这个", "我们",
    ]

    static func unique(_ words: [String], limit: Int) -> [String] {
        var seen = Set<String>()
        var result = [String]()
        for term in words where seen.insert(term.searchKey).inserted {
            result.append(term)
            if result.count == limit { break }
        }
        return result
    }

    private static func words(_ text: String) -> [String] {
        var result = [String]()
        let clean = text.map { $0 == "’" || $0 == "'" || $0 == "-" ? " " : $0 }
        let line = String(clean)
        line.enumerateSubstrings(in: line.startIndex..<line.endIndex, options: .byWords) {
            token, _, _, _ in
            guard let word = token, word.contains(where: \.isLetter), word.count <= 30 else { return }
            let minimum = word.unicodeScalars.contains { $0.properties.isIdeographic } ? 2 : 3
            if word.count >= minimum && !common.contains(word.searchKey) { result.append(word) }
        }
        return result
    }

    /// Page furniture such as "Unit 1 • Lesson 3" may be larger than the actual title.
    static func isRunningHeader(_ line: String) -> Bool {
        let parts = line.searchKey.split { !$0.isLetter }
        let labels: Set<String> = [
            "unit", "page", "lesson", "notes", "chapter", "section", "exercise", "exercises",
            "chapitre", "exercice", "lecon", "unite", "目录", "单元", "第", "章", "节", "课", "页",
        ]
        return !parts.isEmpty && parts.allSatisfy { labels.contains(String($0)) }
    }

    /// For alphabetic scripts, do not match a short concept inside another word.
    static func contains(_ key: String, in text: String) -> Bool {
        if key.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
            return text.contains(key)
        }
        return text.ranges(of: key).contains { match in
            let before = text[..<match.lowerBound].last
            let after = text[match.upperBound...].first
            return before?.isLetter != true && after?.isLetter != true
        }
    }

    /// First appearance breaks ties. Never depend on process-randomized dictionary iteration order.
    static func keywords(heading: String, lines: [String], annotations: Set<String> = []) -> [String] {
        var samples = [(word: String, key: String)]()
        var scores = [String: Int]()
        for line in lines {
            for word in unique(words(line), limit: 24) {
                let key = word.searchKey
                if scores[key] == nil { samples.append((word, key)) }
                scores[key, default: 0] += line == heading ? 8 : (annotations.contains(line) ? 5 : 1)
            }
        }
        return samples.sorted { scores[$0.key, default: 0] > scores[$1.key, default: 0] }
            .prefix(12).map(\.word)
    }

    /// Compare normalized forms, but show the actual spellings on the two pages.
    /// Never silently repair a number in handwriting or in a short technical symbol.
    static func matchKey(_ term: String, scanned: Bool) -> String {
        var key = term.searchKey
        if scanned, key.count >= 6, key.first?.isLetter == true, key.last?.isLetter == true,
            key.filter(\.isNumber).count == 1
        {
            key = key.replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "i")
        }
        if key.count >= 6, key.hasSuffix("s"), !key.hasSuffix("ss"), key.allSatisfy(\.isLetter) {
            key.removeLast()
        }
        return key
    }

    /// The system word tokenizer can drop a name or split a compound into single characters.
    /// Retain short overlapping runs in source order, including names delimited by book marks.
    private static func phrases(_ lines: [OutlineLine]) -> [String] {
        var result = [String]()
        for line in lines.prefix(3) {
            var run = ""
            var quoted = false
            for character in line.text.prefix(120) {
                if character.unicodeScalars.first?.properties.isIdeographic == true {
                    run.append(character)
                    if run.count >= 3 { result.append(String(run.suffix(3))) }
                } else {
                    if quoted && character == "》" && run.count == 2 { result.append(run) }
                    quoted = character == "《"
                    run = ""
                }
            }
        }
        return result
    }

    struct Terms: Sendable {
        let digest: PageDigest
        let title: String
        let keys: [String]
        let phrases: [String]

        func emphasized(_ term: String) -> Bool {
            let key = term.searchKey
            let lines = digest.excerpt.filter { contains(key, in: $0.text.searchKey) }
            return lines.count > 1
                || (lines.contains { $0.origin == .ink }
                    && digest.excerpt.contains { $0.origin != .ink })
        }

        init(_ digest: PageDigest) {
            self.digest = digest
            title = digest.title.searchKey
            phrases = OutlineTopics.phrases(Array(digest.excerpt))
            keys = digest.keywords.map { word in
                let scanned =
                    word.contains(where: \.isNumber)
                    && digest.excerpt.contains {
                        $0.origin == .scan && contains(word.searchKey, in: $0.text.searchKey)
                    }
                return matchKey(word, scanned: scanned)
            }
        }
    }

    static func shared(_ a: Terms, _ b: Terms) -> [String] {
        var seen = Set<String>()
        var matches = [String]()
        var strong = false
        for (i, key) in a.keys.enumerated() {
            guard !common.contains(key), seen.insert(key).inserted, let j = b.keys.firstIndex(of: key)
            else { continue }
            let left = a.digest.keywords[i]
            let right = b.digest.keywords[j]
            let inLeft = contains(left.searchKey, in: a.title)
            let inRight = contains(right.searchKey, in: b.title)
            let salient = inLeft || inRight || (i < 4 && j < 4)
            let minimum = key.unicodeScalars.contains { $0.properties.isIdeographic } ? 3 : 7
            // A single short, ambiguous word needs corroboration in longer notes.
            let emphasizedLeft = a.emphasized(left)
            let emphasizedRight = b.emphasized(right)
            if (emphasizedLeft && emphasizedRight)
                || (inLeft && !inRight && emphasizedRight) || (inRight && !inLeft && emphasizedLeft)
                || (inLeft && inRight && key.count >= 4 && (emphasizedLeft || emphasizedRight))
                || (inLeft && inRight && (a.title == b.title || max(a.keys.count, b.keys.count) <= 3))
                || (salient && key.count >= minimum && i < 5 && j < 5)
            {
                strong = true
            }
            matches.append(left.searchKey == right.searchKey ? left : "\(left) / \(right)")
        }
        if strong || matches.count >= 2 { return matches }
        let right = Set(b.phrases)
        if let phrase = a.phrases.first(where: { right.contains($0) }) { return [phrase] }
        for name in a.phrases where name.count == 2 {
            if b.digest.excerpt.contains(where: { $0.text.contains(name) }) { return [name] }
        }
        for name in b.phrases where name.count == 2 {
            if a.digest.excerpt.contains(where: { $0.text.contains(name) }) { return [name] }
        }
        return []
    }

    static func linked(_ lhs: PageDigest, _ rhs: PageDigest) -> Bool {
        !shared(Terms(lhs), Terms(rhs)).isEmpty
    }

    private static func continues(
        _ lhs: OutlinePage, _ rhs: OutlinePage, starts: Set<Int64>, reading: DeepSeekReading?
    ) -> Bool {
        switch rhs.boundary {
        case .start: return false
        case .join: return true
        case .automatic: break
        }
        if reading == nil, let insight = rhs.insight, insight.previous == lhs.id, insight.usable {
            return insight.topic.link == .same
        }
        guard lhs.digest != nil, rhs.digest != nil else {
            return lhs.state == rhs.state && lhs.digest == nil && rhs.digest == nil
                && lhs.chapterName == nil
        }
        if let left = reading?.matches[lhs.number], let right = reading?.matches[rhs.number] {
            return left.reference == right.reference
        }
        if let insight = rhs.insight, insight.previous == lhs.id, insight.usable {
            return insight.topic.link == .same
        }
        return !starts.contains(rhs.id)
    }

    /// The chapter title often already covers both ends. Prefer an interior page
    /// with terms that recur elsewhere in the section, breaking ties in reading order.
    private static func example(in pages: [OutlinePage]) -> OutlinePage? {
        guard pages.count > 2 else { return nil }
        let keys = pages.map { ($0.digest?.keywords ?? []).map(\.searchKey) }
        var frequency = [String: Int]()
        for words in keys {
            for word in Set(words) { frequency[word, default: 0] += 1 }
        }
        var best: OutlinePage?
        var support = -1
        for index in pages.indices.dropFirst().dropLast() {
            let page = pages[index]
            guard let line = page.digest?.excerpt.first, page.location(of: line) != nil else { continue }
            let score = keys[index].reduce(0) { $0 + frequency[$1, default: 1] - 1 }
            if score > support {
                best = page
                support = score
            }
        }
        return best
    }

    private static func title(_ pages: [OutlinePage], first: OutlinePage, reading: DeepSeekReading?)
        -> String
    {
        if let name = first.chapterName { return name }
        if let topic = reading?.matches[first.number],
            pages.allSatisfy({ reading?.matches[$0.number]?.reference == topic.reference })
        {
            return topic.title
        }
        if let topic = ChapterInsight.heading(in: pages) {
            return topic.topic.title
        }
        let digests = pages.compactMap(\.digest)
        if let initial = digests.first {
            if digests.count > 1 && digests.contains(where: { $0.title != initial.title }) {
                let headings = digests.map { $0.title.searchKey }
                let keys = initial.keywords.filter { keyword in
                    let key = keyword.searchKey
                    return headings.allSatisfy { contains(key, in: $0) }
                }
                if !keys.isEmpty { return keys.prefix(3).joined(separator: " · ") }
                if let last = digests.last, last.title != initial.title {
                    return [initial, last].map { PageIndexer.abbreviate($0.title, limit: 24) }
                        .joined(separator: " · ")
                }
            }
            return initial.title
        }
        switch first.state {
        case .sample: return "手写示例"
        case .excluded: return "未整理的教材页"
        case .empty: return "空白页"
        case .unsupported: return "手写识别不可用"
        case .processing: return "正在整理"
        case .failed: return "待重试"
        case .unreadable, .ready: return "未提取到文字"
        }
    }

    /// Demote recurring, identical headings when there is more specific source material.
    /// This is a read-time projection. No recognition, model work or database writes.
    private static func suppressHeaders(_ pages: [OutlinePage], plan: inout ChapterPlan) -> [OutlinePage] {
        var reduced = [Int64: (PageDigest, PageDigest)]()
        defer { plan.reduced = reduced }
        var counts = [String: Int]()
        for page in pages {
            if let digest = page.digest, !digest.modelAssisted, digest.excerpt.count > 1 {
                counts[digest.anchor.text.searchKey, default: 0] += 1
            }
        }
        guard counts.values.contains(where: { $0 >= 3 }) else { return pages }
        return pages.map { page in
            guard let old = page.digest, !old.modelAssisted,
                counts[old.anchor.text.searchKey, default: 0] >= 3,
                old.excerpt.count > 1
            else { return page }
            let lines = old.excerpt.dropFirst()
            let first = lines[lines.startIndex]
            let digest: PageDigest
            if let prior = plan.reduced[page.id], prior.original == old {
                digest = prior.digest
            } else {
                digest = PageDigest(
                    title: PageIndexer.abbreviate(first.text, limit: 46),
                    summary: old.summary, keywords: keywords(heading: first.text, lines: lines.map(\.text)),
                    anchor: first.fragment, origin: first.origin, modelAssisted: false,
                    evidence: Array(old.evidence.dropFirst()), excerptCount: old.excerptCount.map { $0 - 1 })
            }
            reduced[page.id] = (old, digest)
            return OutlinePage(
                id: page.id, number: page.number, revision: page.revision, state: page.state,
                digest: digest, isPDF: page.isPDF, boundary: page.boundary, chapterName: page.chapterName,
                source: page.location(of: first), insight: page.insight)
        }
    }

    static func build(book: Int64, pages: [OutlinePage], includesUnmarked: Bool) -> NotebookOutline {
        var plan = ChapterPlan()
        return build(book: book, pages: pages, includesUnmarked: includesUnmarked, plan: &plan)
    }

    /// Same boundaries as the local catalogue. No concordance, cross-references,
    /// examples or titles for other chapters are needed by a teaching turn.
    static func chapter(at index: Int, in pages: [OutlinePage], plan: inout ChapterPlan) -> [OutlinePage] {
        let prepared = suppressHeaders(pages, plan: &plan)
        let starts = plan.boundaries(in: prepared)
        func joined(at i: Int) -> Bool {
            continues(prepared[i - 1], prepared[i], starts: starts, reading: nil)
        }
        var left = index, right = index + 1
        while left > 0 && joined(at: left) { left -= 1 }
        while right < prepared.count && joined(at: right) { right += 1 }
        return Array(prepared[left..<right])
    }

    static func build(
        book: Int64, pages: [OutlinePage], includesUnmarked: Bool, plan: inout ChapterPlan,
        previous: NotebookOutline? = nil
    ) -> NotebookOutline {
        let prepared = suppressHeaders(pages, plan: &plan)
        let starts = plan.boundaries(in: prepared)
        return project(
            book: book, pages: prepared, includesUnmarked: includesUnmarked,
            starts: starts, reading: nil,
            index: Concordance(pages: prepared, edges: plan.strong, previous: previous))
    }

    static func project(
        book: Int64, pages: [OutlinePage], includesUnmarked: Bool, starts: Set<Int64>,
        reading: DeepSeekReading?, index: Concordance
    ) -> NotebookOutline {
        var chapters = [NotebookChapter]()
        var group = [OutlinePage]()
        func finish() {
            guard let first = group.first else { return }
            chapters.append(
                NotebookChapter(
                    title: title(group, first: first, reading: reading), first: first, pages: group,
                    example: example(in: group)))
            group = []
        }
        var weights = [String: Int]()
        var topics = [(word: String, key: String)]()
        for page in pages {
            if let previous = group.last, !continues(previous, page, starts: starts, reading: reading) {
                finish()
            }
            group.append(page)
            if let digest = page.digest {
                for (rank, term) in digest.keywords.prefix(5).enumerated() {
                    let key = term.searchKey
                    if weights[key] == nil { topics.append((term, key)) }
                    weights[key, default: 0] += 5 - rank
                }
            }
        }
        finish()
        let ranked = topics.sorted { weights[$0.key, default: 0] > weights[$1.key, default: 0] }
        let selected = pages.compactMap { reading?.matches[$0.number]?.title }
        return NotebookOutline(
            notebookID: book, pages: pages, chapters: chapters,
            topics: unique(selected + ranked.map(\.word), limit: 6), includesUnmarked: includesUnmarked,
            reading: reading, localStarts: starts, index: index)
    }
}
