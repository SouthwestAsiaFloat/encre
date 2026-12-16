import Foundation

/// Page numbers are the transient ordinals of StudyLine, never page or notebook IDs.
/// These fields cannot appear in Concept.refs or in a question's evidence.
struct StudyContext: Encodable, Sendable {
    let page: Int
    var chapter: String?
    var scope: String?
    var topics: [String]?
    var language: String?
    var connected: [Int]?
    var shared: [String]?

    static let limit = 1600

    static func select(from outline: NotebookOutline, for slice: StudySlice,
                       method: GenerationMethod) throws -> [Self] {
        var result = [Self]()
        let byPage = Dictionary(grouping: slice.lines, by: { slice.source($0.id).page })
        let order = Set(slice.lines.filter { !$0.context }.map(\.page))
        let reader = LessonRequest.Background.Reader()
        func safe(_ text: String?, _ length: Int) -> String? {
            guard let text, ChapterReading.eligible(text, limit:length),
                  !LessonQuality.excluded(text), !NoteFact.ignore(text),
                  !text.contains(where: { "。！？?=＝→⇒；;".contains($0) }) else { return nil }
            return text
        }
        func usable(_ p: OutlinePage) -> Bool {
            !p.isPDF && p.state == .ready && p.digest?.origin == .ink &&
                p.source?.notebookID == outline.notebookID && p.source?.isCurrent == true
        }
        for chapter in outline.chapters where chapter.pages.contains(where: { byPage[$0.id] != nil }) {
            let pages = chapter.pages
            let manual = chapter.first.boundary == .start && usable(chapter.first)
                ? safe(chapter.first.chapterName,48) : nil
            for p in pages {
                try Task.checkCancellation()
                if p.state == .unsupported, !p.isPDF, let rows = byPage[p.id],
                   let row = rows.first, p.revision == slice.source(row.id).revision,
                   let verified = p.insight, verified.method == method, verified.usable,
                   order.contains(row.page) {
                    let activeRows = rows.filter { !$0.context }
                    let topics = verified.regions.filter { group in
                        activeRows.allSatisfy { line in group.anchors.contains { $0.text == line.text } }
                    }
                    if !activeRows.isEmpty, topics.count == 1, let label = safe(topics[0].title, 24) {
                        var cue = Self(page: row.page)
                        cue.scope = label
                        if try JSONEncoder().encode(result + [cue]).count <= limit { result.append(cue) }
                        if result.count == 6 { return result }
                    }
                    continue
                }
                guard let rows = byPage[p.id], let row = rows.first, usable(p),
                      p.revision == slice.source(row.id).revision, let digest = p.digest,
                      order.contains(row.page), rows.contains(where: { !$0.text.isEmpty }) else { continue }
                // Only invalidate evidence actually contradicted by a reading.
                // Punctuation-only marks and word spacing cannot veto another citation.
                func key(_ value: String) -> String {
                    NoteFact.normalize(value).filter { !$0.isWhitespace }
                }
                let disputed = rows.compactMap { item -> String? in
                    let e = slice.source(item.id).evidence
                    let old = key([e.focus.text,e.note?.text].compactMap { $0 }.joined(separator:" ｜ "))
                    guard old.contains(where:{ $0.isLetter || $0.isNumber }),
                          slice.unresolved.contains(item.id) || (slice.visual[item.id] != nil && old != key(item.text))
                    else { return nil }
                    return old
                }
                func reliable(_ value: String) -> Bool {
                    let text = key(value)
                    return !disputed.contains { old in
                        old == text || old.contains(text) || (old.count >= 3 && text.contains(old))
                    }
                }
                if let insight = p.insight, !insight.usable && manual == nil { continue }
                let topic = p.insight.flatMap {
                    $0.method == method && $0.usable && reliable($0.topic.quote) ? $0.topic : nil
                }
                // A mixed page has no single safe orientation. Only pass the label of
                // the unique topic supported by every active line in this slice.
                if p.inkTopics.count > 1 {
                    guard p.insight?.method == method else { continue }
                    let tags = p.inkTopics.filter { region in
                        rows.filter { !$0.context }.allSatisfy { line in
                            region.anchors.contains { reliable($0.text) && key($0.text) == key(line.text) }
                        }
                    }
                    guard tags.count == 1, let tag = safe(tags[0].title, 24) else { continue }
                    var cue = Self(page: row.page)
                    cue.chapter = manual
                    cue.scope = tag
                    if try JSONEncoder().encode(result + [cue]).count <= limit { result.append(cue) }
                    if result.count == 6 { return result }
                    continue
                }
                let material = rows.map(\.text)
                let texts = digest.evidence.filter { $0.origin == .ink }.map(\.text).filter(reliable)
                let current = material.joined(separator:" ")
                var cue = Self(page:row.page)
                cue.chapter = manual ?? safe(topic?.title,24)
                cue.scope = safe(topic?.scope,24)
                // Do not transmit generated local summaries or excerpts from other pages.
                // A page heading must actually be present, and must not be a lone answer.
                if cue.scope == nil, !digest.modelAssisted, texts.count > 1,
                   let title = safe(digest.title,32), texts.contains(title),
                   !OutlineTopics.isRunningHeader(title), title != cue.chapter,
                   title.split(whereSeparator:\.isWhitespace).count <= 5 {
                    cue.scope = title
                }
                let keywords = (digest.modelAssisted ? [] : digest.keywords).filter { word in
                    reliable(word) && safe(word,16) != nil && word.count >= 2 && texts.contains { OutlineTopics.contains(word, in:$0) }
                }
                let themes = keywords.filter { cue.scope?.contains($0) != true && cue.chapter?.contains($0) != true }
                if !themes.isEmpty && (cue.chapter == nil || cue.scope == nil) {
                    cue.topics = Array(themes.prefix(3))
                }
                let same = pages.filter { usable($0) && $0.id != p.id && abs($0.number - p.number) <= 1 }
                let neighbors = same.compactMap { byPage[$0.id]?.first?.page }.sorted()
                if !neighbors.isEmpty { cue.connected = neighbors }
                let related = outline.related(to:p).filter { link in
                    usable(link.page) && link.reason != .nearby && link.reason != .deepSeek &&
                    pages.contains(where:{ $0.id == link.page.id }) && link.page.insight?.usable != false
                }.prefix(2)
                let common = related.flatMap(\.terms).filter { word in
                    reliable(word) && word.count >= 2 && safe(word,16) != nil && OutlineTopics.contains(word,in:current) &&
                    related.contains { $0.evidence.map { OutlineTopics.contains(word,in:$0.text) } == true }
                }
                if !common.isEmpty { cue.shared = OutlineTopics.unique(common,limit:2) }
                let supporting = (same + related.map(\.page)).filter { $0.insight?.usable != false }
                    .flatMap { $0.digest?.excerpt.filter { $0.origin == .ink }.map(\.text) ?? [] }
                let titles = [manual, safe(topic?.title,24), cue.scope].compactMap { $0 }
                let names = Set(titles.flatMap { IndexedLanguage.labels(in:$0) })
                let usage = reader.studyLanguage(current:material, nearby:supporting)
                guard names.count <= 1, !usage.conflict,
                      names.isEmpty || usage.language == nil || names.first == usage.language else { continue }
                cue.language = names.first
                if cue.language == nil && usage.mixedScripts { cue.language = usage.language }
                guard cue.chapter != nil || cue.scope != nil || cue.language != nil ||
                      cue.topics != nil || cue.connected != nil || cue.shared != nil else { continue }
                if try JSONEncoder().encode(result + [cue]).count <= limit { result.append(cue) }
                if result.count == 6 { return result }
            }
        }
        return result
    }

    /// A number or identifier found only in non-citable metadata is not
    /// a new classroom fact. Translated and paraphrased claims still need
    /// a separate source-only verification after solving.
    func importsDetail(_ value: String, evidence: String) -> Bool {
        let tags = [chapter,scope].compactMap { $0 } + (topics ?? []) + (shared ?? [])
        let seen = evidence.lowercased()
        let text = value.lowercased()
        return tags.contains { tag in
            let words = tag.lowercased().split { !($0.isNumber || ($0.isASCII && $0.isLetter)) }
            return words.contains { word in
                (word.count >= 3 || word.contains(where: \.isNumber)) && text.contains(word) && !seen.contains(word)
            }
        }
    }

    /// Public subject and language phrases are expected in a question. They can
    /// match a scope verbatim. A private title, identifier or number still
    /// cannot be copied into a prompt that has no such source.
    func copiesMetadata(in prompt: String, evidence: String) -> Bool {
        if importsDetail(prompt, evidence:evidence) { return true }
        guard let title = chapter?.searchKey, title.count > 2,
              title != language?.searchKey, !evidence.searchKey.contains(title) else { return false }
        return prompt.searchKey.contains(title)
    }

    /// Do not use a hidden label itself as the solution or an option.
    /// A fact has to come from the actual linked passages, even when the title looks convincing.
    func containsOnlyInIndex(_ value: String, evidence: String) -> Bool {
        let key = value.searchKey
        guard !key.isEmpty else { return false }
        return ([chapter,scope].compactMap { $0 } + (topics ?? []) + (shared ?? [])).contains { term in
            let t = term.searchKey
            guard !t.isEmpty, !evidence.searchKey.contains(t), t != language?.searchKey else { return false }
            return (t.count > 1 && key.contains(t)) || (key.count >= 2 && t.contains(key) && !evidence.searchKey.contains(key))
        }
    }
}

extension StudySlice {
    func hints(for lines: [StudyLine]) -> [StudyContext] {
        let pages = Set(lines.map(\.page))
        return hints.filter { pages.contains($0.page) }.map { cue in
            var filtered = cue
            let linked = (cue.connected ?? []).filter(pages.contains)
            filtered.connected = linked.isEmpty ? nil : linked
            return filtered
        }
    }
}
