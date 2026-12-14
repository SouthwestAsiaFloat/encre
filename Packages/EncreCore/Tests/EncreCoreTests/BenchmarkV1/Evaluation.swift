#if ENCRE_BENCHMARK
import Foundation
import Testing
@testable import EncreCore

private struct Scores {
    var boundary = Score(), links = Score(), cross = Score(), far = Score(), adjacent = Score()
    var hard = 0, falseLinks = 0
    var withinNegative = 0, withinFalse = 0

    mutating func add(_ v: Volume, starts: Set<Int>, pairs: Set<String>) {
        let book = v.book
        let truth = book.positives
        boundary.record(starts, book.starts)
        links.record(pairs, truth)
        hard += v.negatives.count
        falseLinks += pairs.intersection(v.negatives).count
        var crossChapter = Set<String>()
        var distant = Set<String>()
        var neighbors = Set<String>()
        for i in 1...book.pages.count {
            var same = true
            for j in (i + 1)..<(book.pages.count + 1) {
                let key = "\(i)-\(j)"
                if book.starts.contains(j) { same = false }
                if !same {
                    crossChapter.insert(key)
                    if j == i + 1 { neighbors.insert(key) }
                } else if !truth.contains(key) {
                    withinNegative += 1
                    if pairs.contains(key) { withinFalse += 1 }
                }
                if j - i >= 10 { distant.insert(key) }
            }
        }
        cross.record(pairs.intersection(crossChapter), truth.intersection(crossChapter))
        far.record(pairs.intersection(distant), truth.intersection(distant))
        adjacent.record(pairs.intersection(neighbors), truth.intersection(neighbors))
    }
}

private struct Run {
    let volume: Volume
    let starts: Set<Int>
    let pairs: Set<String>
    let product: [SearchResult]
    let reference: [SearchResult]
}

private func cell(_ score: Score) -> String {
    if score.hits + score.extras + score.misses == 0 { return "—" }
    let p = Double(score.hits) / Double(max(1, score.hits + score.extras))
    let r = Double(score.hits) / Double(max(1, score.hits + score.misses))
    return "\(decimal(p)) / \(decimal(r)) / \(decimal(score.f1))"
}

private func counts(_ s: Score) -> String { "\(s.hits)/\(s.extras)/\(s.misses)" }

private func formatted<T: Comparable>(_ ids: Set<T>) -> String {
    ids.sorted().map { String(describing: $0) }.joined(separator: ",")
}

private func quality(_ runs: [Run], old: Bool = false) -> Scores {
    var result = Scores()
    for row in runs {
        let previous = old ? build5[row.volume.book.name] : nil
        result.add(row.volume, starts: previous?.0 ?? row.starts, pairs: previous?.1 ?? row.pairs)
    }
    return result
}

private func overview(_ label: String, _ runs: [Run], old: Bool = false) -> String {
    let s = quality(runs, old: old)
    let pages = runs.reduce(0) { $0 + $1.volume.book.pages.count }
    return
        "| \(label) | \(pages) | \(cell(s.boundary)) | \(counts(s.boundary)) | \(cell(s.links)) | \(counts(s.links)) |"
}

private func outlineHeader() -> [String] {
    [
        "| 样本 | 页 | 分章 P / R / F1 | TP/FP/FN | 关联 P / R / F1 | TP/FP/FN |",
        "|---|---:|---|---|---|---|",
    ]
}

private func breakdown(_ runs: [Run]) -> [String] {
    let legacy = runs.filter { $0.volume.panel != nil }
    let held = legacy.filter { $0.volume.split == "validation" }
    let added = runs.filter { $0.volume.panel == nil }
    let panels = ["development", "subjects", "documents", "heldOut", "generalization"]
    var lines = ["## 历史对照", "", "Build 5 用冻结预测重算。当前列调用本次编译的 EncreCore。", ""] + outlineHeader()
    for panel in panels + ["原留出", "原全集"] {
        let set =
            panel == "原全集" ? legacy : panel == "原留出" ? held : legacy.filter { $0.volume.panel == panel }
        lines.append(overview(panel + " · Build 5", set, old: true))
        lines.append(overview(panel + " · 当前", set))
    }
    var splits = [("全库", runs), ("新增", added)]
    splits.append(("名著增补前", runs.filter { $0.volume.kind != "名著批注" }))
    splits.append(("首批独立测试", runs.filter { $0.volume.split == "test" && $0.volume.kind != "名著批注" }))
    splits.append(("名著批注", runs.filter { $0.volume.kind == "名著批注" }))
    for split in ["dev", "validation", "test"] {
        splits.append((split, runs.filter { $0.volume.split == split }))
    }
    for lang in Set(added.map(\.volume.language)).sorted() {
        splits.append((lang, added.filter { $0.volume.language == lang }))
    }
    lines += ["", "## 当前本地目录", "", "语种只切分新增书，长本在页对微平均中权重较大。", ""] + outlineHeader()
    for (label, set) in splits { lines.append(overview(label, set)) }
    lines += [
        "", "## 关联难例", "", "跨章按标注切分。远距为页差至少 10。显式负例是重点抽查的子集。", "",
        "| 样本 | 跨章 P / R / F1 | TP/FP/FN | 远距 P / R / F1 | TP/FP/FN | 相邻跨章 TP/FP/FN | 章内负例误报 | 显式负例误报 |",
        "|---|---|---|---|---|---|---|---|",
    ]
    for (label, set) in splits {
        let q = quality(set)
        let hard = q.hard == 0 ? "—" : "\(q.falseLinks)/\(q.hard)"
        lines.append(
            "| \(label) | \(cell(q.cross)) | \(counts(q.cross)) | \(cell(q.far)) | \(counts(q.far)) | \(counts(q.adjacent)) | \(q.withinFalse)/\(q.withinNegative) | \(hard) |"
        )
    }
    lines += [
        "", "## 检索与证据", "", "证据两列的分母是所需证据组，分子限前五页。齐全指全部证据组都有可定位行。落空指前五页没有任何相关页。", "",
        "| 集合与方法 | 题数 | Recall@5 | MRR | 证据留存 | 可定位 | 齐全 | 落空 |",
        "|---|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for (label, set) in splits + [("原留出", held), ("多证据", runs)] {
        let select: (SearchResult) -> Bool = { label != "多证据" || $0.required > 1 }
        lines.append(retrievalRow(label + " · 目录", set.flatMap(\.product).filter(select)))
        lines.append(retrievalRow(label + " · 二元组", set.flatMap(\.reference).filter(select)))
    }
    lines += [
        "", "## 更正行检索", "", "只看标准证据包含更正行的题。名次按目录实际返回顺序，空缺表示未召回。旧页仍是有效笔记。", "",
        "| 书 / 题 | 旧页 | 旧页名次 | 更正页 | 更正页名次 |", "|---|---:|---:|---:|---:|",
    ]
    for run in runs {
        for (task, result) in zip(run.volume.tasks, run.product) {
            func place(_ number: Int) -> String {
                result.rank.firstIndex(of: number).map { String($0 + 1) } ?? "—"
            }
            for (old, new) in run.volume.revisions where task.required.contains(where: { $0.contains(new) }) {
                lines.append(
                    "| \(run.volume.id) / \(task.id) | \(old.page) | \(place(old.page)) | \(new.page) | \(place(new.page)) |"
                )
            }
        }
    }
    lines += ["", "## 分书结果", ""] + outlineHeader()
    for run in runs { lines.append(overview("\(run.volume.id) · \(run.volume.kind)", [run])) }
    return lines
}

func writeLines(_ lines: [String], _ file: URL) throws {
    try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
}

func benchmarkFiles() throws -> (URL, URL) {
    guard let input = ProcessInfo.processInfo.environment["ENCRE_BENCHMARK_DIR"],
        let output = ProcessInfo.processInfo.environment["ENCRE_BENCHMARK_OUTPUT"]
    else {
        throw Invalid("请从 Benchmark/v1/run.sh 运行")
    }
    return (URL(filePath: input), URL(filePath: output))
}

@Test func benchmarkV1Quality() async throws {
    let (root, output) = try benchmarkFiles()
    let volumes = try catalog(root)
    var runs = [Run]()
    var ranking = ["book\ttask\tmethod\texpected\tranking\trecall5\trr\tretained\tlocated"]
    var discrepancies = ["book\tstarts\tlinks\textraStarts\tmissedStarts\textraLinks\tmissedLinks"]
    var modes = [String: Int]()
    for v in volumes {
        let book = v.book
        let result = await book.indexed()
        try check(result.pages.map(\.number) == Array(1...book.pages.count), "索引缺页 \(v.id)")
        for page in result.pages {
            try check(page.digest?.modelAssisted != true, "意外模型结果")
            let mode =
                book.pages[page.number - 1].isEmpty
                ? "空白" : book.scans.contains(page.number) ? "模拟扫描" : page.isPDF ? "模拟文字层" : "模拟手写"
            modes[mode, default: 0] += 1
        }
        let (starts, pairs) = predictions(result)
        let index = BigramIndex(result)
        var product = [SearchResult]()
        var reference = [SearchResult]()
        for q in v.tasks {
            let ranking1 = result.matching(q.text).map(\.number)
            let ranking2 = index.rank(q.text)
            let actual = SearchResult(ranking1, task: q, outline: result, in: book)
            let control = SearchResult(ranking2, task: q, outline: result, in: book)
            product.append(actual)
            reference.append(control)
            ranking.append("\(v.id)\t\(q.id)\tproduct\t\(q.label)\t\(actual.detail)")
            ranking.append("\(v.id)\t\(q.id)\tbigram\t\(q.label)\t\(control.detail)")
        }
        let truth = book.positives
        discrepancies.append(
            [
                v.id, formatted(starts), formatted(pairs),
                formatted(starts.subtracting(book.starts)), formatted(book.starts.subtracting(starts)),
                formatted(pairs.subtracting(truth)), formatted(truth.subtracting(pairs)),
            ].joined(separator: "\t"))
        runs.append(
            Run(volume: v, starts: starts, pairs: pairs, product: product, reference: reference))
    }
    let pilot = OutlineBook.pilot
    let local = await pilot.indexed()
    let simulated = try offlinePilot(local)
    let display = modes.keys.sorted().map { "\($0) \(modes[$0]!)" }.joined(separator: "，")
    let revisions = volumes.reduce(0) { $0 + $1.revisions.count }
    let margins = volumes.flatMap(\.book.pages).filter { $0.contains("@") }.count
    let positives = volumes.reduce(0) { $0 + $1.book.positives.count }
    let potential = volumes.map { $0.book.pages.count }.reduce(0) { $0 + $1 * ($1 - 1) / 2 }
    let pages = volumes.flatMap(\.book.pages)
    let rule = OutlineVersion(indexer: PageIndexer(), parser: nil, handwriting: nil).rule
    var lines = [
        "# Encre Benchmark v1 · 本地目录", "",
        "本地索引规则 `\(rule)`。分章、关联为微平均，检索召回按题平均。", "",
        "\(volumes.count) 本，\(pages.count) 页，\(pages.filter{!$0.isEmpty}.count) 页有内容。\(display)。含旁注 \(margins) 页。",
        "",
        "共 \(positives) 对正例、\(potential-positives) 对负例、\(revisions) 处更正。主集未调用模型。详情见同目录的 rankings.tsv 和 outlines.tsv。",
        "",
    ]
    lines += breakdown(runs)
    lines += ["", "## 另列的 7 页联调样本", "", "| 方法 | 章首 | 正确关联 | 错误关联 |", "|---|---|---:|---:|"]
    for (method, (starts, pairs)) in [
        ("Build 5", build5[pilot.name]!), ("本地", predictions(local)),
        ("离线回放", predictions(simulated)),
    ] {
        lines.append(
            "| \(method) | \(formatted(starts)) | \(pairs.intersection(pilot.positives).count) | \(pairs.subtracting(pilot.positives).count) |"
        )
    }
    try writeLines(lines, output.appending(path: "outline.md"))
    try writeLines(discrepancies, output.appending(path: "outlines.tsv"))
    try writeLines(ranking, output.appending(path: "rankings.tsv"))
    print(lines.prefix(7).joined(separator: "\n"))
}
#endif

#if ENCRE_BENCHMARK && ENCRE_PRIVATE_INPUT
// Opt-in only. No enumeration, raw input, case-level reports, or publishing to the benchmark.
@Test func benchmarkV1LocalOnly() async throws {
    guard let path = ProcessInfo.processInfo.environment["ENCRE_LOCAL_BOOK"], path.hasPrefix("/")
    else {
        throw Invalid("需要单个本地 .book 文件的绝对路径")
    }
    let v: Volume
    do {
        v = try Volume.parse(rows(URL(filePath: path)))
        try validate([v])
    } catch {
        throw Invalid("本地文件无法打开或未通过格式校验，已隐藏原始内容")
    }
    let outline = await v.book.indexed()
    let starts = Set(outline.chapters.dropFirst().map { $0.first.number })
    var pairs = Set<String>()
    for page in outline.pages {
        for link in outline.related(to: page) where link.page.number > page.number {
            pairs.insert("\(page.number)-\(link.page.number)")
        }
    }
    var s = Scores()
    s.add(v, starts: starts, pairs: pairs)
    let actual = v.tasks.map {
        SearchResult(outline.matching($0.text).map(\.number), task: $0, outline: outline, in: v.book)
    }
    print("本地单书 分章", s.boundary.report, "关联", s.links.report)
    print("目录 题数 / Recall@5 / MRR / 留存 / 可定位 / 齐全 / 落空")
    print(retrievalRow("本地", actual))
}
#endif
