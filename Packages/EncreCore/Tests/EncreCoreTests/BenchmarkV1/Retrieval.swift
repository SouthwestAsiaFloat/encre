#if ENCRE_BENCHMARK
import Foundation
import Testing
@testable import EncreCore

/// Experimental control. Same retained lines as the product. No training or cross-book IDF.
struct BigramIndex {
    private var documents = [Set<String>]()
    private var frequency = [String: Int]()

    private static func grams(_ input: String) -> Set<String> {
        let letters = input.searchKey.filter { $0.isLetter || $0.isNumber }
        return Set(zip(letters, letters.dropFirst()).map { String([$0, $1]) })
    }

    init(_ outline: NotebookOutline) {
        for page in outline.pages {
            let keys = (page.digest?.evidence ?? []).reduce(into: Set<String>()) {
                $0.formUnion(Self.grams($1.text))
            }
            documents.append(keys)
            for gram in keys { frequency[gram, default: 0] += 1 }
        }
    }

    func rank(_ query: String) -> [Int] {
        let keys = Self.grams(query).sorted()
        var results = [(Int, Double)]()
        for (i, doc) in documents.enumerated() {
            var score = 0.0
            for key in keys where doc.contains(key) {
                score += log(Double(1 + documents.count) / Double(1 + frequency[key, default: 0])) + 1
            }
            if score > 0 { results.append((i + 1, score)) }
        }
        return results.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }.map(\.0)
    }
}

func decimal(_ value: Double) -> String {
    String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
}

struct SearchResult {
    let rank: [Int]
    let reciprocal: Double
    let recall: Double
    let retained: Int
    let located: Int
    let required: Int

    init(_ ranking: [Int], task: Query, outline: NotebookOutline, in book: OutlineBook) {
        rank = ranking
        let top = Set(ranking.prefix(5))
        let pages = Set(task.required.map { Set($0.map(\.page)) })
        let relevant = pages.reduce(into: Set<Int>()) { $0.formUnion($1) }
        reciprocal = ranking.firstIndex(where: relevant.contains).map { 1 / Double($0 + 1) } ?? 0
        recall = Double(pages.filter { !$0.isDisjoint(with: top) }.count) / Double(pages.count)
        required = task.required.count
        var hits = 0
        var positions = 0
        for group in task.required {
            var found = false
            for ref in group where top.contains(ref.page) {
                let source = book.lines(ref.page)[ref.line - 1]
                let page = outline.pages[ref.page - 1]
                guard let line = page.digest?.evidence.first(where: { $0.fragment == source }) else {
                    continue
                }
                found = true
                if let loc = page.location(of: line), loc.pageID == page.id, loc.pageNumber == ref.page,
                    loc.notebookID == outline.notebookID, loc.revision == page.revision,
                    loc.isCurrent, loc.region == source.region
                {
                    positions += 1
                    break
                }
            }
            if found { hits += 1 }
        }
        retained = hits
        located = positions
    }

    var detail: String {
        [
            rank.map(String.init).joined(separator: ","), decimal(recall), decimal(reciprocal),
            "\(retained)/\(required)", "\(located)/\(required)",
        ].joined(separator: "\t")
    }
}

func retrievalRow(_ name: String, _ results: [SearchResult]) -> String {
    let n = results.count
    guard n > 0 else { return "| \(name) | 0 | — | — | — | — | — | — |" }
    let recall = results.map(\.recall).reduce(0, +) / Double(n)
    let mrr = results.map(\.reciprocal).reduce(0, +) / Double(n)
    let total = results.map(\.required).reduce(0, +)
    let hits = results.map(\.retained).reduce(0, +)
    let positions = results.map(\.located).reduce(0, +)
    let complete = results.filter { $0.located == $0.required }.count
    let misses = results.filter { $0.recall == 0 }.count
    return
        "| \(name) | \(n) | \(decimal(recall)) | \(decimal(mrr)) | \(hits)/\(total) | \(positions)/\(total) | \(complete) | \(misses) |"
}

@Test func benchmarkV1RetrievalDenominators() async throws {
    let b = OutlineBook(name: "例", starts: [], clusters: [], pages: ["东风吹|帆已满", "海浪", "鸟群"])
    let o = await b.indexed()
    let q = try Query("x|1.1+1.2+2.1/3.1|帆|船？|满", in: b)
    let partial = SearchResult([1], task: q, outline: o, in: b)
    #expect(partial.recall == 0.5 && partial.retained == 2 && partial.located == 2)
    let alternative = SearchResult([3, 1], task: q, outline: o, in: b)
    #expect(alternative.recall == 1 && alternative.located == 3)
    let absent = SearchResult([], task: q, outline: o, in: b)
    #expect(absent.reciprocal == 0 && absent.recall == 0 && absent.located == 0)
}
#endif
