import Foundation
import NaturalLanguage

/// Never pass a page digest, a search hit, a whole chapter or another model's
/// generated summary to the teacher. Select small, non-citable orientation cues.
struct LessonChapter: Sendable {
    let section: [OutlinePage]
    let page: OutlinePage
    let snapshot: ChapterSnapshot
    var semanticMethod: GenerationMethod?

    /// Keep the opening page and the closest pages, even in a very long chapter.
    var neighbors: [OutlinePage] {
        let others = section.filter {
            $0.id != page.id && $0.state == .ready && !$0.isPDF && $0.digest?.origin == .ink
        }
        let ordered = others.sorted {
            let a = abs($0.number - page.number), b = abs($1.number - page.number)
            return (a, $0.number) < (b, $1.number)
        }
        if let first = others.first, first.id == section.first?.id, !ordered.prefix(8).contains(first) {
            return Array(ordered.prefix(7)) + [first]
        }
        return Array(ordered.prefix(8))
    }
}

/// An old sentence is evidence of *usage*, never an additional fact to quiz.
/// Use the system's script segmentation so a translation in a different script
/// cannot vote on the language of the term it annotates.
private struct Usage {
    static let minimumConfidence = 0.95
    static let competingConfidence = 0.5
    let script: NLTag
    let words: [String]
    let language: String?
    let confidence: Double

    static func inLine(_ text: String) -> [Self] {
        let tagger = NLTagger(tagSchemes: [.script])
        tagger.string = text
        var groups = [(NLTag, [String])]()
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .script,
                             options: [.omitPunctuation, .omitWhitespace]) { script, span in
            let word = String(text[span]).lowercased().trimmingCharacters(in: .punctuationCharacters)
            guard let script, word.contains(where: \.isLetter) else { return true }
            if groups.last?.0 != script { groups.append((script, [])) }
            groups[groups.count - 1].1.append(word)
            return true
        }
        return groups.map { script, words in
            // A short label in isolation (especially the ambiguous word itself)
            // cannot establish a language, even with a confident top prediction.
            var code: String?
            var confidence = 0.0
            if words.count >= 3 {
                let recognizer = NLLanguageRecognizer()
                recognizer.processString(words.joined(separator: " "))
                if let best = recognizer.dominantLanguage {
                    confidence = recognizer.languageHypotheses(withMaximum: 1)[best, default: 0]
                    code = best.rawValue
                }
            }
            return Self(script: script, words: words, language: code, confidence: confidence)
        }
    }
}

extension LessonRequest.Background {
    /// Lives only while splitting a single saved edit into batches. Never share
    /// text between jobs, even within one notebook.
    final class Reader {
        private var permitted = [String: Bool]()
        private var analyzed = [String: [Usage]]()

        fileprivate func eligible(_ text: String, limit: Int, question: Bool = false) -> Bool {
            guard text.count <= limit, text.utf8.count <= 4 * limit,
                  question || (!text.contains("?") && !text.contains("？")) else { return false }
            if let known = permitted[text] { return known }
            let safe = Exercise.safe(text, limit: limit) && !NoteFact.ignore(text) && !LessonQuality.excluded(text)
                && !text.contains("@") && text.range(of: #"\d{7,}"#, options: .regularExpression) == nil
            permitted[text] = safe
            return safe
        }

        fileprivate func usage(_ line: String) -> [Usage] {
            if let known = analyzed[line] { return known }
            let observations = Usage.inLine(line)
            analyzed[line] = observations
            return observations
        }
    }

    /// Only look for help with fragments that do not already establish a
    /// language. Do not let a common term win by position or repeated copies.
    private static func languages(
        current: [String], onPage: [String], elsewhere: [String], reader: Reader
    ) -> (Related?, Related?) {
        let fragments = current.flatMap(reader.usage)
        let unknown = fragments.filter { $0.confidence < Usage.minimumConfidence }
        guard !unknown.isEmpty else { return (nil, nil) }
        let scripts = Set(unknown.map(\.script))
        let keys = unknown.flatMap(\.words).filter { (2...24).contains($0.count) && $0.allSatisfy(\.isLetter) }
        guard !keys.isEmpty else { return (nil, nil) }
        var votes = [String: Set<String>]()
        var confident = Set<String>()
        var examples = [String: Set<[String]>]()
        var observedScripts = Set<NLTag>()
        var local = Set<String>()
        var localExamples = Set<[String]>()
        for (lines, here) in [(onPage, true), (elsewhere, false)] {
            for line in Set(lines) where reader.eligible(line, limit: 300, question: true) {
                for usage in reader.usage(line) where scripts.contains(usage.script) {
                    // A probable competing language may veto a high-confidence
                    // result, but it cannot supply a positive hint by itself.
                    guard let code = usage.language, usage.confidence > Usage.competingConfidence else { continue }
                    observedScripts.insert(usage.script)
                    if examples[code] == nil { examples[code] = [] }
                    if usage.confidence >= Usage.minimumConfidence {
                        examples[code, default: []].insert(usage.words)
                        if here { localExamples.insert(usage.words) }
                    }
                    for key in keys where usage.words.contains(key) {
                        votes[key, default: []].insert(code)
                        guard usage.confidence >= Usage.minimumConfidence else { continue }
                        confident.insert(key)
                        if here { local.insert(key) }
                    }
                }
            }
        }
        var same = [String: String](), other = [String: String]()
        // Spell out the name in the teaching prompt's language. Short ISO codes
        // can themselves be words and are often misread by smaller models.
        func name(_ code: String) -> String {
            Locale(identifier: "zh-Hans").localizedString(forIdentifier: code) ?? code
        }
        for key in keys where confident.contains(key) && same.count + other.count < 4 {
            guard let observed = votes[key], observed.count == 1, let code = observed.first else { continue }
            let language = name(code)
            if local.contains(key) { same[key] = language } else { other[key] = language }
        }
        // Only count scripts with evidence on *both* sides. An uncertain
        // translation in another script neither votes nor vetoes. A competing
        // language in the same script, including the new text, still vetoes.
        var frequent: String?
        if votes.isEmpty, observedScripts.count == 1, let script = observedScripts.first,
           examples.count == 1, let (code, samples) = examples.first, samples.count >= 2,
           !fragments.contains(where: {
               $0.script == script && $0.confidence > Usage.competingConfidence && $0.language != code
           }) {
            frequent = name(code)
        }
        func cue(_ words: [String: String], _ usual: String?) -> Related? {
            words.isEmpty && usual == nil ? nil : Related(words: words, frequentLanguage: usual)
        }
        return (cue(same, localExamples.count >= 2 ? frequent : nil),
                cue(other, localExamples.count < 2 ? frequent : nil))
    }

    static func select(
        for request: LessonRequest, older: [StudyInput], chapter: LessonChapter?, reader: Reader = Reader()
    ) -> Self? {
        let current = request.changed.flatMap { [$0.text, $0.margin].compactMap { $0 } }
        let seen = Set((request.changed + request.nearby).flatMap { [$0.text, $0.margin].compactMap { $0 } })
        let same = older.flatMap { [$0.evidence.focus.text, $0.evidence.note?.text].compactMap { $0 } }
        let documents = chapter?.neighbors.compactMap(\.digest) ?? []
        let lines = documents.flatMap { $0.evidence.filter { $0.origin == .ink }.map(\.text) }
        let (onPage, otherPage) = languages(current: current, onPage: same.filter { !seen.contains($0) },
                                            elsewhere: lines.filter { !seen.contains($0) }, reader: reader)
        var heading: String?
        var scope: String?
        let meaning = chapter?.section.first(where: { $0.id == chapter?.page.id })?.insight
        if let meaning, !meaning.usable, chapter?.section.first?.chapterName == nil {
            guard let onPage else { return nil }
            return Self(chapter: nil, topics: [], samePage: onPage, sameChapter: nil)
        }
        if let first = chapter?.section.first {
            if first.boundary == .start, let name = first.chapterName, reader.eligible(name, limit: 48) {
                heading = name
            } else if let meaning, meaning.usable, meaning.method == chapter?.semanticMethod,
                      let label = ChapterInsight.heading(in: chapter?.section ?? []),
                      label.method == meaning.method, reader.eligible(label.topic.title, limit: 24) {
                heading = label.topic.title
                if reader.eligible(meaning.topic.scope, limit: 24) { scope = meaning.topic.scope }
            } else if let digest = first.digest, digest.origin == .ink, digest.evidence.count > 1 {
                // The fallback page title can be a whole sentence, an example,
                // or a model paraphrase. Only an actual heading is eligible.
                let title = digest.title
                let available = first.id != chapter?.page.id || same.contains(title)
                let repeated = chapter?.section.dropFirst().contains { $0.digest?.title == title } == true
                let prominent = digest.evidence.dropFirst().allSatisfy {
                    digest.anchor.region.height > $0.fragment.region.height * 1.25
                }
                if available, !seen.contains(title), reader.eligible(title, limit: 40), !OutlineTopics.isRunningHeader(title),
                   repeated || prominent || reader.usage(title).flatMap(\.words).count <= 3,
                   !title.contains(where: { "。！？.!?…=＝→⇒；;".contains($0) }),
                   digest.evidence.contains(where: { $0.text == title && $0.origin == .ink }),
                   ![onPage, otherPage].compactMap({ $0 }).flatMap({ $0.words.keys })
                       .contains(where: { title.lowercased().contains($0) }) {
                    heading = title
                }
            }
        }

        // Repeated, extractive themes must be grounded on independent pages.
        // Rank by document frequency, breaking ties in proximity order.
        var counts = [String: Int]()
        var ordered = [String]()
        for digest in documents {
            var unique = Set<String>()
            for term in digest.keywords where reader.eligible(term, limit: 16) {
                let key = term.lowercased()
                guard !unique.contains(term), !current.contains(where: { $0.lowercased().contains(key) }),
                      heading?.lowercased().contains(key) != true,
                      digest.evidence.contains(where: {
                          $0.origin == .ink && OutlineTopics.contains(term, in: $0.text)
                              && reader.eligible($0.text, limit: 300)
                      }) else { continue }
                unique.insert(term)
                if counts[term] == nil { ordered.append(term) }
                counts[term, default: 0] += 1
            }
        }
        let topics = ordered.filter { counts[$0, default: 0] >= 2 }
            .sorted { counts[$0, default: 0] > counts[$1, default: 0] }.prefix(3)
        guard heading != nil || !topics.isEmpty || onPage != nil || otherPage != nil else { return nil }
        return Self(chapter: heading, scope: scope, topics: Array(topics), samePage: onPage, sameChapter: otherPage)
    }
}

/// Only a standardized language name may become a public condition. Neither
/// the model's title, the chapter scope, nor a lesson objective is a solver hint.
enum IndexedLanguage {
    private static let names: [(String, String)] = {
        let zh = Locale(identifier:"zh-Hans")
        let en = Locale(identifier:"en")
        return Locale.LanguageCode.isoLanguageCodes.compactMap { code in
            guard let label = zh.localizedString(forLanguageCode:code.identifier),
                  let english = en.localizedString(forLanguageCode:code.identifier),
                  (2...14).contains(label.count), label != code.identifier, label != english else { return nil }
            return (label, english.lowercased())
        }
    }()

    static func labels(in title: String) -> Set<String> {
        let words = Set(title.lowercased().split { !$0.isLetter }.map(String.init))
        return Set(names.compactMap { label, english in
            title.contains(label) || (english.count >= 4 && words.contains(english)) ? label : nil
        })
    }

    static func consensus(_ values: [String?]) -> String? {
        guard let first = values.first ?? nil, values.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    static func name(for page: OutlinePage, method: GenerationMethod) -> String? {
        guard page.state == .ready, !page.isPDF else { return nil }
        if page.boundary == .start, let title = page.chapterName {
            let match = labels(in:title)
            return match.count == 1 ? match.first : nil
        }
        guard let insight = page.insight, insight.method == method, insight.usable else { return nil }
        let title = labels(in:insight.topic.title)
        let scope = labels(in:insight.topic.scope)
        guard title.count == 1, scope.isEmpty || scope == title else { return nil }
        return title.first
    }
}

extension Practice {
    func oriented(to label: String?) -> Self {
        guard let label, !prompt.contains(label),
              !IndexedLanguage.labels(in:([solution] + wrong).joined(separator:" ")).contains(label)
        else { return self }
        var copy = self
        copy.prompt = "〔" + label + "〕" + prompt
        return copy
    }
}

extension LessonRequest.Background.Reader {
    /// Only a sufficiently long, confidently identified script run can supply
    /// a language. Ignore the interface language in bilingual annotations.
    func studyLanguage(current: [String], nearby: [String]) -> (language: String?, conflict: Bool, mixedScripts: Bool) {
        let locale = Locale(identifier:"zh-Hans")
        func codes(_ lines: [String]) -> Set<String> {
            Set(lines.flatMap(usage).compactMap { item in
                guard item.confidence >= Usage.minimumConfidence, let language = item.language,
                      let name = locale.localizedString(forLanguageCode:language),
                      name != locale.localizedString(forLanguageCode:locale.language.languageCode?.identifier ?? "") else { return nil }
                return name
            })
        }
        let mixed = Set(current.flatMap(usage).map(\.script)).count > 1
        let own = codes(current)
        if !own.isEmpty { return (own.count == 1 ? own.first : nil, own.count > 1, mixed) }
        let keys = Set(current.flatMap(usage).flatMap(\.words).filter { $0.count >= 3 })
        let repeats = nearby.filter { !keys.isDisjoint(with:usage($0).flatMap(\.words)) }
        let others = codes(repeats)
        return (others.count == 1 ? others.first : nil, others.count > 1, mixed)
    }
}

extension RecallRelation {
    /// For repeated, explicit bilingual pairs, infer the language from the
    /// learning side as a whole. The UI language supplies the gloss. Never
    /// apply this to monolingual definitions, mixed clauses or a lone term.
    static func directions(_ points: [Concept], in lines: [StudyLine]) -> [Int:Self] {
        struct Entry {
            let index: Int
            let pair: RecallRelation
            let gloss, expression: String
        }
        let locale = Locale(identifier:"zh-Hans")
        func gloss(_ text: String) -> Bool {
            let letters = text.filter(\.isLetter)
            return !letters.isEmpty && letters.range(of:#"^\p{Han}+$"#,options:.regularExpression) != nil
        }
        var pages = [Int:[Entry]]()
        for (i,point) in points.enumerated() {
            guard let pair = point.relation, gloss(pair.cue) != gloss(pair.answer),
                  point.supported(in:lines) else { continue }
            let sources = lines.filter { pair.refs.contains($0.id) }
            guard let page = sources.first?.page, sources.allSatisfy({ $0.page == page }),
                  pair.grounded(sources.map(\.text)) else { continue }
            let (cue,answer) = gloss(pair.cue) ? (pair.cue,pair.answer) : (pair.answer,pair.cue)
            guard answer.range(of:#"\p{Han}"#,options:.regularExpression) == nil,
                  !answer.contains(where:\.isNumber), answer.filter(\.isLetter).count >= 2 else { continue }
            pages[page,default:[]].append(.init(index:i,pair:pair,gloss:cue,expression:answer))
        }
        var result = [Int:Self]()
        for entries in pages.values where Set(entries.map(\.expression)).count >= 3 {
            let usages = Usage.inLine(entries.map(\.expression).joined(separator:" "))
            guard usages.count == 1, let usage = usages.first, usage.confidence >= Usage.minimumConfidence,
                  let language = usage.language, let label = locale.localizedString(forLanguageCode:language),
                  language != locale.language.languageCode?.identifier, label != language else { continue }
            let stated = entries.reduce(into:Set<String>()) { $0.formUnion(IndexedLanguage.labels(in:$1.pair.instruction)) }
            // A conflicting third language is a reason to abstain.
            guard stated.isSubset(of:[label,"中文","汉语"]) else { continue }
            for entry in entries {
                result[entry.index] = Self(refs:entry.pair.refs,cue:entry.gloss,answer:entry.expression,
                    instruction:"依次写出对应的" + label + "完整表达，名词保留冠词。")
            }
        }
        return result
    }
}
