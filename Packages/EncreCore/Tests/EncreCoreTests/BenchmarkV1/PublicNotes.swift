#if ENCRE_BENCHMARK && ENCRE_PUBLIC && os(macOS)
import Foundation
import PDFKit
import Testing
import Vision
@testable import EncreCore

private struct Sheet {
    let number: Int
    let layout: PrintLayout
    let sourceLines: [String]
    let regions: [Int: PageRegion]
}

private func region(_ rect: CGRect, in area: CGRect) -> PageRegion? {
    let box = rect.intersection(area)
    guard !box.isEmpty else { return nil }
    let x = max(0, (box.minX - area.minX) / area.width)
    let y = max(0, (area.maxY - box.maxY) / area.height)
    return PageRegion(
        x: x, y: y, width: min(1 - x, box.width / area.width),
        height: min(1 - y, box.height / area.height))
}

// Mac adapter. Preserve the PDF's own crop box, physical page numbers and glyph positions.
private func typeset(_ file: URL) throws -> [Sheet] {
    let document = try #require(PDFDocument(url: file))
    try check(document.pageCount == 78, "公开 PDF 版本不符")
    return try (7...61).map { n in
        let page = try #require(document.page(at: n - 1))
        let area = page.bounds(for: .cropBox)
        let string = try #require(page.string)
        let lines = string.components(separatedBy: "\n")
        var words = [Fragment]()
        var regions = [Int: PageRegion]()
        var start = 0
        for (i, line) in lines.enumerated() {
            for token in line.split(whereSeparator: \.isWhitespace) {
                let range = NSRange(token.startIndex..<token.endIndex, in: line)
                let end = start + NSMaxRange(range)
                guard end <= page.numberOfCharacters else { continue }
                var bounds = CGRect.null
                for j in (start + range.location)..<end {
                    let glyph = page.characterBounds(at: j)
                    if !glyph.isEmpty { bounds = bounds.union(glyph) }
                }
                guard let box = region(bounds, in: area) else { continue }
                words.append(Fragment(String(token), at: box))
                regions[i + 1] = regions[i + 1]?.together(box) ?? box
            }
            start += line.utf16.count + 1
        }
        try check(!words.isEmpty, "PDF 文字层为空 \(n)")
        return Sheet(
            number: n, layout: PrintLayout(words: words, scanned: false), sourceLines: lines,
            regions: regions)
    }
}

// Page crops are independent of search labels. Source boxes use the whole photograph's coordinates.
private func photographed(_ file: URL) throws -> [Sheet] {
    let windows = [
        CGRect(x: 0.085, y: 0.42, width: 0.393, height: 0.42),
        CGRect(x: 0.555, y: 0.11, width: 0.445, height: 0.72),
    ]
    return try windows.enumerated().map { i, window in
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = true
        request.regionOfInterest = window
        try VNImageRequestHandler(url: file, options: [:]).perform([request])
        let words = (request.results ?? []).compactMap { observation -> Fragment? in
            // Vision returns boxes relative to the requested window, not the full photograph.
            let local = observation.boundingBox
            let rect = CGRect(
                x: window.minX + local.minX * window.width,
                y: window.minY + local.minY * window.height,
                width: local.width * window.width, height: local.height * window.height)
            guard let text = observation.topCandidates(1).first?.string,
                let box = region(rect, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            else { return nil }
            return Fragment(text, at: box)
        }
        try check(!words.isEmpty, "公开照片未读出任何行，无法评测 \(i+1)")
        return Sheet(
            number: i + 1, layout: PrintLayout(words: words, scanned: true), sourceLines: [],
            regions: [:])
    }
}

private func build(_ sheets: [Sheet]) async throws -> NotebookOutline {
    var pages = [OutlinePage]()
    for input in sheets {
        let digest = await PageIndexer().digest(ink: [], printLayout: input.layout)
        let number = input.number
        let id = Int64(number)
        let source = digest.map {
            SourceLocation(
                notebookID: 1, notebookTitle: "", pageID: id, pageNumber: number,
                revision: 1, currentRevision: 1, region: $0.anchor.region)
        }
        pages.append(
            OutlinePage(
                id: id, number: number, revision: 1, state: digest == nil ? .unreadable : .ready,
                digest: digest, isPDF: true, boundary: .automatic, chapterName: nil, source: source))
    }
    return OutlineTopics.build(book: 1, pages: pages, includesUnmarked: true)
}

private func comparePublicPairs(_ root: URL, _ outline: NotebookOutline) throws -> [String] {
    let rows = try rows(root.appending(path: "torino.labels")).filter { !$0.hasPrefix("#") }
    var gold = Set<Int>()
    var positive = Set<String>()
    var negative = Set<String>()
    for raw in rows {
        let fields = raw.components(separatedBy: " ")
        let pages = fields.dropFirst().compactMap(Int.init)
        try check(
            pages.count == fields.count - 1 && pages.allSatisfy { (7...61).contains($0) }
                && pages.sorted() == pages && Set(pages).count == pages.count, "页号无效 \(raw)")
        if fields[0] == "starts" {
            try check(gold.isEmpty && pages.first == 7 && pages.count == 15, "章首缺失")
            gold = Set(pages.dropFirst())
        } else {
            try check(pages.count == 2 && ["+", "-"].contains(fields[0]), "页对无效 \(raw)")
            let key = "\(pages[0])-\(pages[1])"
            try check(!positive.contains(key) && !negative.contains(key), "重复或冲突 \(key)")
            if fields[0] == "+" { positive.insert(key) } else { negative.insert(key) }
        }
    }
    try check(!gold.isEmpty && positive.count + negative.count == 30, "公开标注缺失")
    let (starts, pairs) = predictions(outline)
    var boundaries = Score()
    var sampled = Score()
    boundaries.record(starts, gold)
    sampled.record(pairs.intersection(positive.union(negative)), positive)
    return [
        "都灵第 7–61 页（55 页）按原书章节计分。仅在预标的 30 个页对上计算关联，其他页对不作负例。", "",
        "- 分章 \(boundaries.report)", "- 抽样关联 \(sampled.report)",
        "- 误切 \(starts.subtracting(gold).sorted())，漏切 \(gold.subtracting(starts).sorted())",
        "- 误连 \(pairs.intersection(negative).sorted())，漏连 \(positive.subtracting(pairs).sorted())",
    ]
}

private func assess(
    _ id: String, _ sheets: [Sheet], _ outline: NotebookOutline, _ tasks: [[String]]
) throws -> [String] {
    var read = 0
    var hits = 0
    var located = 0
    var reciprocal = 0.0
    var detail = [String]()
    let selected = tasks.filter { $0[0] == id }
    try check(selected.count == (id == "torino" ? 7 : 4), "缺题 \(id)")
    for t in selected {
        guard let n = Int(t[2]), let input = sheets.first(where: { $0.number == n }),
            let page = outline.pages.first(where: { $0.number == n })
        else { throw Invalid("公开页号 \(t[1])") }
        let key = t[4].searchKey
        let box: PageRegion
        if id == "torino" {
            guard let i = Int(t[3]), let rect = input.regions[i],
                input.sourceLines[i - 1].searchKey.contains(key)
            else { throw Invalid("PDF 证据行变化 \(t[1])") }
            box = rect
        } else {
            let r = t[3].components(separatedBy: ",").compactMap(Double.init)
            guard r.count == 4, let rect = PageRegion(x: r[0], y: r[1], width: r[2], height: r[3])
            else {
                throw Invalid("照片框错误 \(t[1])")
            }
            box = rect
        }
        func matches(_ line: Fragment) -> Bool {
            line.region.overlapX(box) > 0 && line.region.overlapY(box) > 0
                && line.text.searchKey.contains(key)
        }
        let present = input.layout.words.contains(where: matches)
        let ranking = outline.matching(t[5]).map(\.number)
        if let rank = ranking.firstIndex(of: n) { reciprocal += 1 / Double(rank + 1) }
        let hit = ranking.prefix(5).contains(n)
        let found =
            hit
            && (page.digest?.evidence ?? []).contains { line in
                guard matches(line.fragment), let loc = page.location(of: line) else { return false }
                return loc.pageID == page.id && loc.revision == page.revision && loc.isCurrent
                    && loc.region == line.fragment.region
            }
        if present { read += 1 }
        if hit { hits += 1 }
        if found { located += 1 }
        detail.append(
            "| \(t[1]) | \(n) | \(present ? "是":"否") | \(ranking.prefix(5).map(String.init).joined(separator:",")) | \(found ? "是":"否") |"
        )
    }
    return [
        "", "### \(id)", "",
        "原始输入在标注区域命中目标词 \(read)/\(selected.count)，Recall@5 \(decimal(Double(hits)/Double(selected.count)))，MRR \(decimal(reciprocal/Double(selected.count)))，前五页可定位 \(located)/\(selected.count)。",
        "",
        "| 题 | 原页 | 输入有词 | 目录前五 | 可定位 |", "|---|---:|---|---|---|",
    ] + detail
}

@Test func benchmarkV1PublicNotes() async throws {
    let (root, output) = try benchmarkFiles()
    let dir = root.appending(path: "public")
    let tasks = try rows(dir.appending(path: "tasks.txt")).map { $0.components(separatedBy: "|") }
    try check(
        tasks.count == 11 && tasks.allSatisfy { $0.count == 8 && $0.allSatisfy { !$0.isEmpty } }
            && Set(tasks.map { $0[1] }).count == tasks.count, "公开题字段缺失或重复")
    let pdf = try typeset(dir.appending(path: "cache/torino.pdf"))
    let photo = try photographed(dir.appending(path: "cache/cornell.jpg"))
    let italian = try await build(pdf)
    let english = try await build(photo)
    var report = [
        "## 公开笔记独立对照", "", "PDFKit 读取排版笔记。Vision 在 Mac 上读取手写照片左右两页，未使用试卷作标签。两页不单算分章 F1。", "",
    ]
    report += try comparePublicPairs(dir, italian)
    report += try assess("torino", pdf, italian, tasks)
    report += try assess("cornell", photo, english, tasks)
    report += ["", "康奈尔跨页关联（标注为同一主题的一对）命中 \(predictions(english).1.contains("1-2") ? 1 : 0)/1。"]
    try writeLines(report, output.appending(path: "public.md"))
}
#endif
