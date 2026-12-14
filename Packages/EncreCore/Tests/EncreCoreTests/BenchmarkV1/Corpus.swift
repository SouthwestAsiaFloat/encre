#if ENCRE_BENCHMARK
import Foundation
import Testing
@testable import EncreCore

struct Invalid: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw Invalid(message) }
}

func rows(_ file: URL) throws -> [String] {
    try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline).map(
        String.init)
}

extension OutlineBook {
    func lines(_ n: Int) -> [Fragment] {
        let parts = fragments(on: n)
        return parts.body + parts.margin
    }
}

struct Citation: Hashable {
    let page: Int
    let line: Int

    init(_ raw: String, in book: OutlineBook) throws {
        let parts = raw.components(separatedBy: ".")
        guard parts.count == 2, let n = Int(parts[0]), (1...book.pages.count).contains(n),
            let i = Int(parts[1]), i > 0, i <= book.lines(n).count
        else {
            throw Invalid("\(book.name) 无效引文 \(raw)")
        }
        page = n
        line = i
    }
}

struct Query {
    let id: String
    let text: String
    let required: [[Citation]]
    let label: String
    let question: String
    let answer: String

    init(_ raw: String, in book: OutlineBook) throws {
        let f = raw.components(separatedBy: "|")
        try check(
            f.count == 5 && f.allSatisfy { !$0.searchKey.isEmpty }, "\(book.name) 任务字段缺失 \(raw)")
        id = f[0]
        label = f[1]
        text = f[2]
        question = f[3]
        answer = f[4]
        var seen = Set<Citation>()
        required = try label.components(separatedBy: "+").map { group in
            try group.components(separatedBy: "/").map { ref in
                let citation = try Citation(ref, in: book)
                try check(seen.insert(citation).inserted, "重复引文 \(raw)")
                return citation
            }
        }
    }
}

struct Volume {
    let id: String
    let family: String
    let split: String
    let kind: String
    let language: String
    let book: OutlineBook
    let tasks: [Query]
    var panel: String? = nil
    var negatives: Set<String> = []
    var revisions: [(Citation, Citation)] = []

    static func parse(_ rows: [String]) throws -> Volume {
        let m = rows.first?.components(separatedBy: "|") ?? []
        try check(m.count == 7 && m.prefix(6).allSatisfy { !$0.searchKey.isEmpty }, "缺少书目或来源")
        try check(["dev", "validation", "test"].contains(m[2]), "无效集合 \(m[0])")
        var chapters = Set<Int>()
        var tags = [String: [Int]]()
        var scans = Set<Int>()
        var pages = [String]()
        var tasks = [String]()
        var changes = [String]()
        var negatives = [String]()
        for row in rows.dropFirst() {
            let value = String(row.dropFirst(2))
            switch row.prefix(2) {
            case "# ":
                try check(
                    !value.searchKey.isEmpty && chapters.insert(pages.count + 1).inserted, "空章 \(row)")
            case "? ": tasks.append(value)
            case "! ": changes.append(value)
            case "- ": negatives.append(value)
            default:
                let f = row.split(separator: " ", maxSplits: 2).map(String.init)
                let n = pages.count + 1
                try check(f.count == 3 && [String(n), "\(n)*"].contains(f[0]), "页序或缺少标注 \(m[0]) \(row)")
                if f[0].hasSuffix("*") { scans.insert(n) }
                let parts = f[2].components(separatedBy: "@")
                let body = parts[0].components(separatedBy: "|")
                try check(
                    parts.count <= 2 && body.count <= 7
                        && (body + parts.dropFirst()).allSatisfy { !$0.searchKey.isEmpty && $0.count <= 300 },
                    "行或旁注无效 \(row)")
                pages.append(f[2])
                if f[1] != "-" {
                    for tag in f[1].components(separatedBy: ",") {
                        try check(!tag.isEmpty && tag != "-", "缺少关联标注 \(row)")
                        tags[tag, default: []].append(n)
                    }
                }
            }
        }
        try check(chapters.remove(1) != nil && !pages.isEmpty && !tasks.isEmpty, "\(m[0]) 缺章、页或任务")
        for (tag, list) in tags {
            try check(list.count >= 2 && Set(list).count == list.count, "\(m[0]) 孤立或重复关联 \(tag)")
        }
        let book = OutlineBook(
            name: m[5], starts: chapters, clusters: Array(tags.values), pages: pages,
            header: m[6].isEmpty ? nil : m[6], scans: scans)
        var volume = Volume(
            id: m[0], family: m[1], split: m[2], kind: m[4], language: m[3], book: book,
            tasks: try tasks.map { try Query($0, in: book) })
        for change in changes {
            let refs = try change.components(separatedBy: " ").map { try Citation($0, in: book) }
            try check(
                refs.count == 2 && refs[0].page < refs[1].page
                    && !volume.revisions.contains { $0.0 == refs[0] }, "更正冲突 \(change)")
            volume.revisions.append((refs[0], refs[1]))
        }
        for negative in negatives {
            let parts = negative.components(separatedBy: " ")
            guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]),
                a > 0, a < b, b <= pages.count,
                volume.negatives.insert("\(a)-\(b)").inserted
            else {
                throw Invalid("负例无效 \(negative)")
            }
        }
        return volume
    }
}

func validate(_ volumes: [Volume]) throws {
    var ids = Set<String>()
    var names = Set<String>()
    var questions = Set<String>()
    var texts = Set<String>()
    var assignments = [String: String]()
    for v in volumes {
        let book = v.book
        try check(ids.insert(v.id).inserted && names.insert(book.name).inserted, "重复书目 \(v.id)")
        let family = v.family.searchKey
        try check(assignments[family] == nil || assignments[family] == v.split, "同源泄漏 \(family)")
        assignments[family] = v.split
        let range = 1...book.pages.count
        try check(
            !book.starts.contains(1) && book.starts.union(book.scans).allSatisfy(range.contains),
            "无效边界或扫描页 \(v.id)")
        for cluster in book.clusters {
            try check(
                cluster.count >= 2 && Set(cluster).count == cluster.count
                    && cluster.allSatisfy { range.contains($0) && !book.pages[$0 - 1].isEmpty },
                "无效关联 \(v.id)")
        }
        try check(v.negatives.isDisjoint(with: book.positives), "正负冲突 \(v.id)")
        for (i, raw) in book.pages.enumerated() where !raw.isEmpty {
            let key = raw.searchKey.filter { $0.isLetter || $0.isNumber }
            try check(!key.isEmpty && texts.insert(key).inserted, "重复页或跨集泄漏 \(v.id) p\(i+1)")
        }
        var taskIDs = Set<String>()
        for task in v.tasks {
            try check(
                taskIDs.insert(task.id).inserted && questions.insert(task.question.searchKey).inserted,
                "重复任务 \(v.id) \(task.id)")
        }
    }
}

func catalog(_ root: URL) throws -> [Volume] {
    let groups = [
        ("development", OutlineBook.development), ("subjects", OutlineBook.subjects),
        ("documents", OutlineBook.documents), ("heldOut", OutlineBook.heldOut),
        ("generalization", OutlineBook.generalization),
    ]
    var legacy = [String: String]()
    for row in try rows(root.appending(path: "legacy.qa")) {
        let pair = row.split(separator: "|", maxSplits: 1)
        try check(pair.count == 2 && legacy[String(pair[0])] == nil, "旧任务 \(row)")
        legacy[String(pair[0])] = String(pair[1])
    }
    var result = [Volume]()
    for (panel, books) in groups {
        for book in books {
            let id = "old-" + book.name
            let split = ["heldOut", "generalization"].contains(panel) ? "validation" : "dev"
            guard let row = legacy.removeValue(forKey: book.name), build5[book.name] != nil else {
                throw Invalid("\(id) 缺旧版预测或任务")
            }
            result.append(
                Volume(
                    id: id, family: id, split: split, kind: panel, language: "旧集混合",
                    book: book, tasks: [try Query(row, in: book)], panel: panel))
        }
    }
    try check(result.count == 23 && legacy.isEmpty && build5.count == 24, "历史清单变化")
    let files = try FileManager.default.contentsOfDirectory(
        at: root.appending(path: "books"),
        includingPropertiesForKeys: nil)
    for file in files.filter({ $0.pathExtension == "book" }).sorted(by: { $0.path < $1.path }) {
        let volume = try Volume.parse(rows(file))
        try check(volume.id == file.deletingPathExtension().lastPathComponent, "书 ID 和文件名不一致")
        result.append(volume)
    }
    let pilot = OutlineBook.pilot
    try validate(
        result + [
            Volume(
                id: "pilot", family: "pilot", split: "pilot", kind: "pilot", language: "中法",
                book: pilot, tasks: [])
        ])
    try check(result.count == 33 && result.flatMap(\.tasks).count == 139, "v1 缺书或缺任务")
    for (split, n) in ["dev": 335, "validation": 112, "test": 135] {
        try check(
            result.filter { $0.split == split }.flatMap(\.book.pages).count == n, "v1 集合变化 \(split)")
    }
    return result
}

@Test func benchmarkV1RejectsCorruption() throws {
    let sample = ["a|source|dev|中文|读书|甲|", "# 章", "1 x 一行", "2 x 两行", "? q|2.1|两行|几行|二"]
    let valid = try Volume.parse(sample)
    for (index, value) in [
        (1, "# "), (2, "1 一行"), (3, "3 x 错序"), (3, "2 y 孤立"),
        (4, "? q|3.1|越界|几行|二"), (4, "? q|1.2|越界|几行|二"), (4, "? q|1.1|行|几行|"),
    ] {
        var bad = sample
        bad[index] = value
        #expect(throws: Invalid.self) { try Volume.parse(bad) }
    }
    for row in ["! 2.1 1.1", "- 1 2", "# 尾部空章", "? q|1.1|行|几行|二"] {
        #expect(throws: Invalid.self) { try validate([Volume.parse(sample + [row])]) }
    }
    var other = ["b|source|test|中文|读书|乙|", "# 章", "1 x 三行", "2 x 四行", "? p|1.1|三行|多少|三"]
    #expect(throws: Invalid.self) { try validate([valid, Volume.parse(other)]) }
    other[0] = "b|else|test|中文|读书|乙|"
    other[2] = "1 x 一 行。"
    #expect(throws: Invalid.self) { try validate([valid, Volume.parse(other)]) }
}
#endif
