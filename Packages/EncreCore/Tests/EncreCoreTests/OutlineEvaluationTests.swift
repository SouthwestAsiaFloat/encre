import Foundation
import Testing

@testable import EncreCore

struct Score {
    var hits = 0
    var extras = 0
    var misses = 0

    mutating func record<T>(_ predicted: Set<T>, _ expected: Set<T>) {
        hits += predicted.intersection(expected).count
        extras += predicted.subtracting(expected).count
        misses += expected.subtracting(predicted).count
    }

    var f1: Double { Double(2 * hits) / Double(max(1, 2 * hits + extras + misses)) }

    var report: String {
        String(
            format: "TP %d FP %d FN %d P %.3f R %.3f F1 %.3f", hits, extras, misses,
            Double(hits) / Double(max(1, hits + extras)),
            Double(hits) / Double(max(1, hits + misses)), f1)
    }
}

// Frozen predictions from Build 5, captured using this harness before changing the inference code.
// Store outputs, not a parallel implementation of the 0.6 algorithm.
private func allPairs(_ numbers: [Int]) -> Set<String> {
    Set(numbers.flatMap { i in numbers.filter { $0 > i }.map { "\(i)-\($0)" } })
}

let build5: [String: (Set<Int>, Set<String>)] = [
    "法语出行": (
        [3, 5, 7, 8, 9, 10],
        ["1-2", "1-3", "1-8", "1-9", "2-8", "2-9", "3-4", "3-8", "3-9", "5-10", "5-6", "6-10", "8-9"]
    ),
    "光具座观察": ([2, 3, 5, 6, 7, 8], ["1-2", "1-7", "1-8", "2-4", "2-7", "2-8", "3-4", "7-8"]),
    "力学推导": ([4, 6, 8, 9], ["1-2", "1-3", "1-9", "2-3", "2-9", "3-9", "4-5", "6-7"]),
    "语法": ([3, 4, 5, 6, 7, 8, 9], ["1-2", "1-3", "1-9", "3-9", "4-5", "4-7", "7-8"]),
    "化学课后问答": ([4, 6, 8], ["1-2", "1-3", "1-8", "2-3", "2-8", "3-8", "4-5", "5-6", "5-7", "6-7"]),
    "天文": ([], allPairs([1, 2, 3, 4, 5, 6, 7, 8])),
    "野外课": ([8, 9], allPairs([1, 2, 3, 4, 5, 6, 7, 9])),
    "电路讲义": ([], allPairs([1, 2, 3, 4, 5, 6, 7, 8])),
    "数据课": ([3, 5, 6, 10], ["1-10", "1-2", "2-10", "3-4", "6-7", "7-8", "8-9"]),
    "语文作文互评": ([3, 4, 5, 6, 8], ["1-2", "1-8", "2-8", "3-8", "6-7"]),
    "计算机与音乐": (
        [3, 4, 5, 7, 9],
        ["1-10", "1-2", "1-3", "1-9", "2-10", "2-3", "2-9", "3-4", "3-9", "5-6", "7-8", "9-10"]
    ),
    "化学实验": ([3, 4, 5, 6, 8, 10], ["1-2", "2-3", "4-5", "6-7", "6-8", "6-9", "7-8", "7-9", "8-9"]),
    "剧场节目单": ([5, 6, 7], ["1-2", "1-3", "1-7", "2-3", "3-4"]),
    "光与声": ([3, 4, 6, 7, 8, 9], ["1-2", "1-3", "1-6", "1-9", "2-6", "4-5"]),
    "工坊": ([], allPairs([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])),
    "中文阅读批注": ([2, 3, 5, 7, 8, 9], ["1-2", "1-8", "5-6"]),
    "洗护标签": ([2, 3, 5, 7, 8], ["1-7", "2-5", "3-4", "3-6", "4-6", "5-6"]),
    "语文随堂": ([2, 3, 5, 6, 8], ["1-2", "1-8", "2-8", "3-4", "3-7", "6-7"]),
    "安装指南": ([], allPairs([1, 2, 3, 4, 5, 6, 7, 8, 9])),
    "虚构社区会议": (
        [5, 6],
        [
            "1-2", "1-3", "1-4", "1-8", "2-3", "2-4", "2-8", "3-4", "6-7", "6-8", "6-9", "7-8", "7-9",
            "8-9",
        ]
    ),
    "博物馆展签": ([2, 3, 4, 5, 7], ["5-6"]),
    "双语食谱": ([3, 4, 5, 6, 7, 8], ["1-2", "1-3", "1-4", "1-8", "2-8", "3-4", "3-8", "4-8"]),
    "出行须知": ([], allPairs([1, 2, 3, 4, 5, 6, 7, 8, 9])),
    "跨语言小样": ([2, 3, 4, 5, 6, 7], ["3-5", "4-6"]),
]

func predictions(_ result: NotebookOutline) -> (Set<Int>, Set<String>) {
    let starts = Set(result.chapters.dropFirst().map { $0.first.number })
    var pairs = Set<String>()
    for page in result.pages {
        for link in result.related(to: page) where link.page.number > page.number {
            #expect(link.evidence.flatMap { link.page.location(of: $0) }?.pageID == link.page.id)
            pairs.insert("\(page.number)-\(link.page.number)")
        }
    }
    return (starts, pairs)
}

extension OutlineBook {
    var positives: Set<String> {
        var pairs = Set<String>()
        for group in clusters {
            for i in group {
                for j in group where i < j { pairs.insert("\(i)-\(j)") }
            }
        }
        return pairs
    }
}

private func evaluate(_ books: [OutlineBook], split: String) async -> (Score, Score) {
    var oldStarts = Score()
    var oldPairs = Score()
    var boundaries = Score()
    var links = Score()
    for book in books {
        guard let previous = build5[book.name] else {
            Issue.record("Missing Build 5 predictions for \(book.name)")
            continue
        }
        oldStarts.record(previous.0, book.starts)
        oldPairs.record(previous.1, book.positives)
        let outline = await book.indexed()
        let (starts, pairs) = predictions(outline)
        boundaries.record(starts, book.starts)
        links.record(pairs, book.positives)
        #expect(outline.pages.count == book.pages.count)
        for (page, raw) in zip(outline.pages, book.pages) {
            #expect(raw.isEmpty == (page.digest == nil))
            if let digest = page.digest {
                #expect(!digest.modelAssisted && page.source?.region == digest.anchor.region)
                #expect(page.source?.revision == page.revision)
            }
        }
        if ProcessInfo.processInfo.environment["ENCRE_SHOW_CASES"] == split {
            print(book.name, "starts", starts.sorted(), "pairs", pairs.sorted())
            for page in outline.pages {
                print(page.number, page.digest?.title ?? "-", page.digest?.keywords ?? [])
            }
        }
    }
    print(split, "Build 5 | boundaries", oldStarts.report, "| links", oldPairs.report)
    print(
        split, books.map { $0.pages.count }.reduce(0, +), "pages | boundaries", boundaries.report,
        "| links", links.report)
    if split != "pilot" {
        #expect(boundaries.f1 > oldStarts.f1)
        #expect(links.f1 > oldPairs.f1)
    }
    return (boundaries, links)
}

@Test func developmentOutlineQuality() async {
    _ = await evaluate(OutlineBook.development, split: "development")
}

@Test func heldOutOutlineQuality() async {
    let (boundaries, links) = await evaluate(OutlineBook.heldOut, split: "heldOut")
    #expect(boundaries.f1 >= 0.85 && links.f1 >= 0.80)
}

@Test func transferOutlineQuality() async {
    _ = await evaluate(OutlineBook.subjects, split: "subjects")
    _ = await evaluate(OutlineBook.documents, split: "documents")
    _ = await evaluate([OutlineBook.pilot], split: "pilot")
}

@Test func generalizationOutlineQuality() async {
    _ = await evaluate(OutlineBook.generalization, split: "generalization")
}
