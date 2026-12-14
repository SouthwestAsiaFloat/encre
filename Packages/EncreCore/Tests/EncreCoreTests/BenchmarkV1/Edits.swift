#if ENCRE_BENCHMARK
import Foundation
import Testing
@testable import EncreCore

// The oracle describes the intended visible lines, independently of EncreCore signatures.
private struct Row: Codable, Equatable {
    var text: String
    var slot: Int
    var y: Double { [0.12, 0.36, 0.72][slot] }
    var stroke: InkStroke {
        let id = UUID(
            uuidString: slot == 1
                ? "00000000-0000-0000-0000-000000000002" : "00000000-0000-0000-0000-000000000001")!
        return InkStroke(
            id: id, region: PageRegion(x: 0.1, y: y, width: 0.7, height: 0.04)!,
            geometry: Data(text.utf8))
    }
}

private struct Change {
    let action: Character
    let rows: [Row]
    let ink: Int
    var digests: Int { rows.isEmpty ? 0 : 1 }
}

private struct Script {
    let id: String
    let original: [Row]
    let control: [Row]
    let steps: [Change]

    init(_ row: String, books: [String: OutlineBook]) throws {
        let fields = row.components(separatedBy: " ")
        guard fields.count == 4, let book = books[fields[0]], fields[3].count >= 2 else {
            throw Invalid("缺少编辑步骤或目标 \(row)")
        }
        func source(_ id: String) throws -> String {
            let ref = try Citation(id, in: book)
            return book.lines(ref.page)[ref.line - 1].text
        }
        let a = try source(fields[1])
        let b = try source(fields[2])
        try check(a.searchKey != b.searchKey, "编辑内容重复 \(row)")
        id = fields.prefix(3).joined(separator: "/")
        original = [Row(text: a, slot: 0)]
        control = [Row(text: b, slot: 0)]
        var current = original
        var stack = [[Row]]()
        var edits = [Change]()
        for action in fields[3] {
            let before = current
            switch action {
            case "a" where current.count == 1 && current[0].text == a:
                current.append(Row(text: b, slot: 1))
            case "m" where !current.isEmpty:
                current[0].slot = current[0].slot == 0 ? 2 : 0
            case "w", "h", "o":
                try check(current.count == 1, "改写须针对单行 \(row)")
                current[0].text = current[0].text == a ? b : a
            case "e" where !current.isEmpty: current.removeLast()
            case "c" where !current.isEmpty: current.removeAll()
            case "u" where !stack.isEmpty: current = stack.removeLast()
            default: throw Invalid("无效编辑 \(action) \(row)")
            }
            if action != "u" { stack.append(before) }
            edits.append(
                Change(action: action, rows: current, ink: current.filter { !before.contains($0) }.count))
        }
        steps = edits
    }
}

private actor Probe {
    var lines = 0, digests = 0
    func ink() { lines += 1 }
    func summary() { digests += 1 }
    func take() -> (Int, Int) {
        defer {
            lines = 0
            digests = 0
        }
        return (lines, digests)
    }
}

private struct Observation {
    let id: String
    let action: Character
    let revision: Int64
    let lines: Int
    let digests: Int
    let issues: [String]
    var tsv: String {
        "\(id)\t\(action)\t\(revision)\t\(lines)\t\(digests)\t\(issues.isEmpty ? "ok" : issues.joined(separator:","))"
    }
}

private func play(_ script: Script) async throws -> [Observation] {
    var results = [Observation]()
    try await withStudyStore { store, url in
        let notebook = try await store.createNotebook(title: "fixture", paper: .plain)
        _ = try await store.appendPage(to: notebook, paper: .plain)
        let pages = try await store.pages(in: notebook)
        let target = pages[0].id
        let probe = Probe()
        let adapter = HandwritingIndexer(version: "v1") { data in
            let input = try JSONDecoder().decode([Row].self, from: data)
            return HandwritingPage(strokes: input.map(\.stroke)) { indices in
                await probe.ink()
                return indices.map { input[$0].text }.joined(separator: " ")
            }
        }
        let runtime = AgentRuntime(
            store: store, settle: 0, render: mask, extract: { _, _ in [] },
            handwriting: adapter,
            outline: PageIndexer { _ in
                await probe.summary()
                return nil
            })
        let version = try #require(runtime.outlineVersion)
        func outline() async throws -> NotebookOutline {
            try await store.outline(notebookID: notebook, version: version)
        }
        func claim(_ queue: AnalysisQueue) async throws -> AnalysisJob {
            guard
                case .run(let job) = try await store.nextAnalysis(
                    at: .now, settle: 0, queue: queue, discovery: [.page(target)]),
                job.pageID == target
            else { throw Invalid("无法领取旧版本 \(script.id)") }
            return job
        }
        func settle(_ rev: Int64, empty: Bool) async throws -> NotebookOutline {
            await runtime.resume()
            try await eventually {
                let current = try await outline().pages
                return current[0].revision == rev && current[0].state == (empty ? .unreadable : .ready)
                    && current[1].state == .ready
            }
            await runtime.suspend()
            return try await outline()
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(script.original)
        var rev = try await store.save(data, for: target, expecting: 0)
        try await store.save(encoder.encode(script.control), for: pages[1].id, expecting: 0)
        var last = try await settle(rev, empty: false)
        let control = last.pages[1]
        try check(await probe.take() == (2, 2), "初始索引 \(script.id)")
        for step in script.steps {
            var issues = [String]()
            let old = last.pages[0]
            var late: AnalysisJob?
            // Recommit identical ink, then keep a real same-rule lease open across the next save.
            if step.action == "h" || step.action == "o" {
                rev = try await store.save(data, for: target, expecting: rev)
                let ink = try await claim(.handwriting(adapter.rule))
                if step.action == "h" {
                    late = ink
                } else {
                    try check(
                        try await store.finishHandwriting(ink, removed: [], added: [], at: .now), "预备旧目录任务失败")
                    late = try await claim(.outline(version.rule, handwriting: version.handwriting))
                }
            }
            data = try encoder.encode(step.rows)
            rev = try await store.save(data, for: target, expecting: rev)
            if let late {
                let accepted: Bool
                if step.action == "h" {
                    let removed = try await store.previousLines(for: late)
                    accepted = try await store.finishHandwriting(
                        late, removed: Array(removed.values), added: [], at: .now)
                } else {
                    accepted = try await store.finishOutline(late, digest: old.digest, at: .now)
                }
                if accepted { issues.append("accepted-stale") }
            }
            let pending = try await outline()
            if pending.pages[0].source != nil || pending.pages[0].digest != nil
                || !pending.related(to: old).isEmpty
            {
                issues.append("stale-outline")
            }
            let queries = [script.original[0].text, script.control[0].text]
            for query in queries {
                let matches = try await store.searchHandwriting(query, rule: adapter.rule).matches
                if matches.contains(where: { $0.source.pageID == target }) {
                    issues.append("stale-search")
                }
            }
            last = try await settle(rev, empty: step.rows.isEmpty)
            let (ink, digests) = await probe.take()
            if ink != step.ink || digests != step.digests {
                issues.append("scope-expected-\(step.ink)-\(step.digests)")
            }
            if last.pages[1] != control { issues.append("other-page") }
            let updated = last.pages[0]
            if !last.related(to: old).isEmpty { issues.append("stale-link") }
            for query in queries {
                let matches = try await store.searchHandwriting(query, rule: adapter.rule).matches.filter {
                    $0.source.pageID == target && $0.text == query
                }
                let expected = step.rows.filter { $0.text == query }
                if matches.count != expected.count { issues.append("search-membership") }
                for (match, row) in zip(matches, expected) {
                    let location = match.source
                    if !location.isCurrent || location.revision != rev
                        || !(location.region.y...location.region.y + location.region.height).contains(
                            row.y + 0.02)
                    {
                        issues.append("search-position")
                    }
                }
            }
            if let digest = updated.digest {
                if updated.source?.revision != rev || updated.source?.isCurrent != true
                    || Set(digest.evidence.map(\.text)) != Set(step.rows.map(\.text))
                {
                    issues.append("outline-content")
                }
                for line in digest.evidence {
                    guard let loc = updated.location(of: line), loc.pageID == target, loc.revision == rev,
                        let row = step.rows.first(where: { $0.text == line.text }),
                        (loc.region.y...loc.region.y + loc.region.height).contains(row.y + 0.02)
                    else {
                        issues.append("outline-position")
                        continue
                    }
                }
            } else if !step.rows.isEmpty || updated.source != nil {
                issues.append("empty-index")
            }
            results.append(
                Observation(
                    id: script.id, action: step.action, revision: rev, lines: ink, digests: digests,
                    issues: issues))
        }
        let fresh = CanvasStore(databaseURL: url)
        let drawing = try await fresh.drawing(for: target)
        let reopened = try await fresh.outline(notebookID: notebook, version: version)
        try check(
            drawing.data == data && drawing.revision == rev && reopened.pages == last.pages,
            "重开后画稿或索引变化 \(script.id)")
    }
    return results
}

@Test func benchmarkV1Edits() async throws {
    let (root, output) = try benchmarkFiles()
    let books = Dictionary(uniqueKeysWithValues: try catalog(root).map { ($0.id, $0.book) })
    let scripts = try rows(root.appending(path: "edits.txt")).filter { !$0.hasPrefix("#") }.map {
        try Script($0, books: books)
    }
    try check(scripts.count == 120 && Set(scripts.map(\.id)).count == scripts.count, "编辑集缺失或重复")
    var results = [Observation]()
    for script in scripts {
        do { results += try await play(script) } catch { throw Invalid("\(script.id) \(error)") }
    }
    let expected = scripts.map(\.steps.count).reduce(0, +)
    try check(results.count == expected, "有未执行步骤")
    let failures = results.filter { !$0.issues.isEmpty }
    let failed = Set(failures.map(\.id)).count
    try writeLines(
        ["case\taction\trevision\trecognitions\tdigests\tresult"] + results.map(\.tsv),
        output.appending(path: "edits.tsv"))
    let summary =
        "\(scripts.count) 组重开，\(scripts.count-failed) 组通过，\(failed) 组失败。\(expected) 步中 \(failures.count) 步失败。"
    var report = [
        "## 动态编辑", "", summary, "", "只统计编辑后的识别和摘要入口。每组初始化另有两页各调用一次。", "",
        "| 操作 | 步数 | 识别行 | 摘要调用 | 失败步骤 |", "|---|---:|---:|---:|---:|",
    ]
    for (key, name) in [
        ("a", "补写"), ("m", "移动"), ("e", "擦行"), ("c", "清页"), ("u", "撤销"), ("w", "改写"),
        ("h", "旧手写结果晚到并改写"), ("o", "旧目录结果晚到并改写"), ("*", "合计"),
    ] {
        let s = results.filter { key == "*" || key == String($0.action) }
        try check(!s.isEmpty, "操作缺失 \(name)")
        report.append(
            "| \(name) | \(s.count) | \(s.map(\.lines).reduce(0,+)) | \(s.map(\.digests).reduce(0,+)) | \(s.filter{!$0.issues.isEmpty}.count) |"
        )
    }
    try writeLines(report, output.appending(path: "edits.md"))
    print(summary)
    #expect(failures.isEmpty, "\(failures.prefix(5).map(\.tsv))")
}
#endif
