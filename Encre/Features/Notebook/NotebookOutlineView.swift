import EncreCore
import SwiftUI

struct NotebookOutlineView: View {
    let library: Library
    let book: Notebook
    @Environment(\.dismiss) private var dismiss
    @State private var outline: NotebookOutline?
    @State private var detailID: Int64?
    @State private var projection = UUID()
    @State private var results: (request: Request, hits: [OutlineHit])?
    @State private var related: (request: Request, links: [RelatedPage])?

    private struct Request: Equatable {
        let projection: UUID
        let term: String
    }

    @State private var query = ""
    @State private var expanded = Set<Int64>()
    @State private var issue: String?
    @State private var confirmFull = false
    @State private var renaming: OutlinePage?
    @State private var name = ""
    @State private var compact = false
    @State private var preview: NotebookOutline?

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Group {
                if let outline {
                    catalog(outline)
                } else if issue != nil {
                    Button("重新加载目录") { run { try await refresh() } }
                } else {
                    ProgressView("读取目录")
                }
            }
            .navigationTitle("笔记目录")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $detailID) { id in
                if let outline, let page = outline.pages.first(where: { $0.id == id }) {
                    details(page, in: outline)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if let outline { options(outline) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("outline.close")
                }
            }
        }
        .sheet(isPresented: showing($preview)) {
            if let preview { DeepSeekPreview(library: library, outline: preview) }
        }
        .task(id: library.searchRevision) {
            do { try await refresh() } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
        .alert("整理整本教材？", isPresented: $confirmFull) {
            Button("开始整理") { run { try await library.setOutlineScope(true, in: book.id) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将在本机读取未标注的页面，扫描件可能较慢。只生成目录，不会新增复习题。")
        }
        .alert("重命名章节", isPresented: showing($renaming), presenting: renaming) { page in
            TextField("章节名称", text: $name)
            Button("保存") { change(.start, page, title: name) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 80)
            Button("取消", role: .cancel) {}
        }
        .alert("目录操作未完成", isPresented: showing($issue), presenting: issue) { _ in
            Button("好") {}
        } message: { message in
            Text(message)
        }
    }

    private func catalog(_ outline: NotebookOutline) -> some View {
        let request = Request(projection: projection, term: term)
        return List {
            Section {
                overview(outline)
            }
            if term.isEmpty {
                ForEach(outline.chapters) { chapter in
                    Section {
                        chapterTitle(chapter)
                        if compact && !expanded.contains(chapter.id) {
                            if let page = chapter.example, let line = page.digest?.evidence.first {
                                Button {
                                    locate(page, line: line)
                                } label: {
                                    HStack {
                                        Label("第 \(page.number) 页", systemImage: "scope")
                                            .foregroundStyle(Style.accent)
                                        Text(line.text).lineLimit(1).foregroundStyle(Style.ink)
                                    }
                                    .font(.subheadline)
                                }
                                .accessibilityHint("定位章内原文")
                                .accessibilityIdentifier("outline.example.\(page.number)")
                            }
                        } else if chapter.pages.count > 4 && chapter.pages.allSatisfy({ $0.digest == nil })
                            && !expanded.contains(chapter.id)
                        {
                            Button("展开 \(chapter.pages.count) 页") { expanded.insert(chapter.id) }
                        } else {
                            ForEach(chapter.pages) { page in row(page, in: chapter) }
                        }
                    }
                }
            } else if let results, results.request == request {
                if results.hits.isEmpty {
                    ContentUnavailableView.search(text: term)
                } else {
                    Section("搜索结果 · \(results.hits.count) 页") {
                        ForEach(results.hits) { hit in row(hit.page, in: nil, hit: hit) }
                    }
                }
            } else {
                ProgressView("正在搜索")
            }
        }
        .task(id: request) {
            guard !request.term.isEmpty else {
                results = nil
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(90))
                let hits = await Self.search(outline, for: request.term)
                try Task.checkCancellation()
                results = (request, hits)
            } catch { return }
        }
        .listSectionSpacing(14)
        .scrollContentBackground(.hidden)
        .background(Style.sidebar)
        .scrollDismissesKeyboard(.interactively)
        .searchable(
            text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索原文、章节和关键词")
    }

    private func overview(_ outline: NotebookOutline) -> some View {
        let pages = outline.pages
        let ready = pages.filter { $0.state == .ready }.count
        let pending = pages.filter { $0.state == .processing }.count
        let excluded = pages.filter { $0.state == .excluded }.count
        let failed = pages.filter { $0.state == .failed }.count
        return VStack(alignment: .leading, spacing: 10) {
            Text(book.title).font(.title2.weight(.semibold)).foregroundStyle(Style.ink)
            HStack {
                Text("共 \(pages.count) 页 · 已收录 \(ready) 页")
                if pending > 0 {
                    ProgressView().controlSize(.small)
                    Text("正在整理 \(pending) 页")
                }
            }
            .font(.subheadline).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine).accessibilityIdentifier("outline.progress")
            if let reading = outline.reading {
                let range = reading.selection.range
                VStack(alignment: .leading, spacing: 4) {
                    Text("DeepSeek · 第 \(range.lowerBound)–\(range.upperBound) 页中 \(reading.matches.count) 页")
                        .font(.subheadline.bold())
                    Text(
                        "\(reading.model) · \(reading.milliseconds) ms · 输入 \(reading.inputTokens) / 输出 \(reading.outputTokens) tokens"
                    )
                    .font(.caption).foregroundStyle(.secondary)
                    Button("恢复本地目录") { library.clearReading() }.buttonStyle(.borderless)
                }
            }
            if !outline.topics.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(outline.topics, id: \.self) { topic in
                            Button(topic) { query = term == topic ? "" : topic }
                                .font(.subheadline.weight(.medium))
                                .buttonStyle(.bordered).buttonBorderShape(.capsule)
                        }
                    }
                }
            }
            if ready > 0 && term.isEmpty {
                Button(
                    compact ? "显示全部页面" : "只看章节（\(outline.chapters.count) 节）",
                    systemImage: compact ? "list.bullet" : "list.bullet.indent"
                ) {
                    compact.toggle()
                    expanded.removeAll()
                }
                .buttonStyle(.borderless).accessibilityIdentifier("outline.compact")
            }
            if excluded > 0 {
                Button("补齐整本教材（另有 \(excluded) 页）", systemImage: "book") { confirmFull = true }
                    .buttonStyle(.borderless).accessibilityIdentifier("outline.full")
            }
            if failed > 0 {
                Button("重试 \(failed) 页", systemImage: "arrow.clockwise") { rebuild(failedOnly: true) }
                    .buttonStyle(.borderless)
            }
        }.padding(.vertical, 6)
    }

    private func options(_ outline: NotebookOutline) -> some View {
        Menu {
            Button("用 DeepSeek 分章…", systemImage: "cloud") { preview = outline }
                .disabled(!outline.pages.contains { $0.digest != nil })
                .accessibilityIdentifier("outline.deepseek")
            if outline.includesUnmarked {
                Button("只整理有笔迹的页", systemImage: "pencil") {
                    run { try await library.setOutlineScope(false, in: book.id) }
                }
            }
            Button("重新整理目录", systemImage: "arrow.clockwise") { rebuild(failedOnly: false) }
        } label: {
            Label("目录选项", systemImage: "ellipsis.circle")
        }.accessibilityIdentifier("outline.options")
    }

    private func chapterTitle(_ chapter: NotebookChapter) -> some View {
        let start = chapter.first.number
        let end = chapter.lastNumber
        return HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text(start == end ? "第 \(start) 页" : "第 \(start)–\(end) 页")
                    .font(.caption.weight(.semibold)).foregroundStyle(Style.accent)
                Text(chapter.title).font(.headline).foregroundStyle(Style.ink)
                if let summary = chapter.interpretation {
                    Text("自动概括 · " + summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("outline.chapter.\(start)")
            Spacer()
            if compact {
                let open = expanded.contains(chapter.id)
                Button(open ? "收起" : "展开", systemImage: open ? "chevron.up" : "chevron.down") {
                    if open { expanded.remove(chapter.id) } else { expanded.insert(chapter.id) }
                }
                .buttonStyle(.borderless).accessibilityIdentifier("outline.expand.\(start)")
            }
            Menu {
                Button("重命名章节", systemImage: "pencil") {
                    name = chapter.title
                    renaming = chapter.first
                }
                if start > 1 {
                    Button("与上一节合并", systemImage: "arrow.up.to.line") { change(.join, chapter.first) }
                }
                if chapter.first.boundary != .automatic {
                    Button("恢复自动分章", systemImage: "arrow.counterclockwise") {
                        change(.automatic, chapter.first)
                    }
                }
            } label: {
                Label("编辑章节", systemImage: "ellipsis").labelStyle(.iconOnly).frame(width: 44, height: 44)
            }.accessibilityIdentifier("outline.edit.\(start)")
        }
        .listRowBackground(Style.tint.opacity(0.7))
    }

    @concurrent
    private static func search(_ outline: NotebookOutline, for term: String) async -> [OutlineHit] {
        outline.search(term)
    }

    @concurrent
    private static func links(_ outline: NotebookOutline, from page: OutlinePage) async -> [RelatedPage] {
        outline.related(to: page)
    }

    private func row(_ page: OutlinePage, in chapter: NotebookChapter?, hit: OutlineHit? = nil) -> some View {
        HStack {
            Button {
                locate(page, line: hit?.line ?? outline?.reading?.matches[page.number]?.line)
            } label: {
                HStack(spacing: 14) {
                    Text("\(page.number)").font(.callout.monospacedDigit().weight(.medium))
                        .foregroundStyle(page.id == library.page?.id ? .white : Style.accent)
                        .frame(minWidth: 34, minHeight: 34)
                        .background(page.id == library.page?.id ? Style.accent : Style.tint, in: Circle())
                    VStack(alignment: .leading, spacing: 4) {
                        if let hit {
                            Text(hit.explanation).font(.caption.weight(.medium))
                                .foregroundStyle(Style.accent)
                        }
                        if let digest = page.digest {
                            if digest.title != chapter?.title || digest.title == digest.summary {
                                Text(digest.title).foregroundStyle(Style.ink).fontWeight(.medium)
                            }
                            if let hit = hit?.line,
                                hit.text != digest.title
                            {
                                Text(hit.text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            } else if digest.summary != digest.title {
                                Text(digest.summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(
                                    2)
                            }
                        } else {
                            Text(page.explanation).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("打开原页").accessibilityIdentifier("outline.page.\(page.number)")
            Button {
                detailID = page.id
            } label: {
                Image(systemName: "info.circle").font(.title3).frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("摘要和相关页").accessibilityIdentifier("outline.detail.\(page.number)")
        }
        .contextMenu { pageActions(page, chapterStart: chapter?.first.id == page.id) }
    }

    private func details(_ page: OutlinePage, in outline: NotebookOutline) -> some View {
        let request = Request(projection: projection, term: String(page.id))
        let links = related?.request == request ? related?.links ?? [] : []
        let isStart = outline.chapters.contains { $0.id == page.id }
        return List {
            if let digest = page.digest {
                if let topic = outline.reading?.matches[page.number] {
                    Section("DeepSeek 分组 · 主题词出自第 \(topic.reference) 页") {
                        Text(topic.title).font(.headline)
                        Text(topic.quote)
                        Button("定位本页引文", systemImage: "scope") { locate(page, line: topic.line) }
                        if topic.reference != page.number,
                            let other = outline.pages.first(where: { $0.number == topic.reference })
                        {
                            Button("核对第 \(topic.reference) 页主题词") {
                                locate(other, line: outline.reading?.matches[topic.reference]?.line)
                            }
                        }
                        Text("已匹配原文。页面之间是否同一主题，请结合下方上下文判断。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section(digest.modelAssisted ? "端侧摘要" : "原文摘录") {
                    Text(digest.title).font(.title3.bold())
                    if digest.summary != digest.title { Text(digest.summary) }
                    if !digest.keywords.isEmpty {
                        Text(digest.keywords.joined(separator: " · ")).foregroundStyle(Style.accent).font(
                            .callout)
                    }
                }
                Section(digest.origin == .ink ? "手写原文" : (digest.origin == .scan ? "扫描件原文" : "教材原文")) {
                    Text(digest.anchor.text).textSelection(.enabled)
                    Button("定位原文", systemImage: "scope") { locate(page) }
                        .accessibilityIdentifier("outline.locate")
                }
            } else {
                Section {
                    Text(page.explanation)
                    Button("打开原页", systemImage: "book") { locate(page) }
                }
            }
            if !links.isEmpty {
                Section {
                    ForEach(links) { link in
                        comparison(link, from: page, outline: outline)
                    }
                } header: {
                    Text("相关页 · \(links.count)")
                } footer: {
                    Text("点按引文回到对应位置。相同用词可能有不同含义，请对照两处原文。")
                }
            }
            if let digest = page.digest, digest.evidence.count > 1 {
                Section("更多原文 · 点按定位") {
                    ForEach(digest.evidence.indices, id: \.self) { index in
                        let line = digest.evidence[index]
                        if line.fragment != digest.anchor {
                            Button {
                                locate(page, line: line)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(line.origin == .ink ? "手写" : (line.origin == .scan ? "扫描件" : "教材"))
                                        .font(.caption)
                                    Text(line.text).foregroundStyle(Style.ink)
                                }
                            }
                            .accessibilityIdentifier("outline.evidence.\(index)")
                        }
                    }
                }
            }
            if !isStart || page.boundary != .automatic {
                Section("章节") { pageActions(page, chapterStart: isStart) }
            }
        }
        .navigationTitle("第 \(page.number) 页")
        .task(id: request) {
            let matches = await Self.links(outline, from: page)
            if !Task.isCancelled { related = (request, matches) }
        }
    }

    private func comparison(_ link: RelatedPage, from page: OutlinePage, outline: NotebookOutline)
        -> some View
    {
        let section = outline.chapters.first { $0.pages.contains(where: { $0.id == link.id }) }
        let cross = section?.pages.contains(where: { $0.id == page.id }) == false
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("第 \(link.page.number) 页").font(.headline)
                if cross, let section {
                    Text("跨章 · " + section.title).foregroundStyle(.secondary).lineLimit(1)
                        .font(.caption)
                }
            }
            Text(link.explanation + " · " + link.terms.joined(separator: " · "))
                .font(.subheadline.weight(.medium)).foregroundStyle(Style.accent)
                .accessibilityIdentifier("outline.reason.\(link.page.number)")
            Button {
                locate(page, line: link.sourceEvidence)
            } label: {
                quote("本页", link.sourceEvidence)
            }
            .accessibilityIdentifier("outline.from.\(link.page.number)")
            if let ref = link.expression, ref.page.id != page.id, ref.page.id != link.id {
                Button {
                    locate(ref.page, line: ref.line)
                } label: {
                    quote("第 \(ref.page.number) 页对照", ref.line)
                }
                .accessibilityIdentifier("outline.reference.\(link.page.number)")
            }
            if let line = link.evidence {
                Button {
                    locate(link.page, line: line)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        if let title = link.page.digest?.title, title != line.text {
                            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Style.ink)
                        }
                        quote("第 \(link.page.number) 页", line)
                    }
                }
                .accessibilityIdentifier("outline.related.\(link.page.number)")
            }
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 5)
    }

    private func quote(_ label: String, _ line: OutlineLine) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(Style.accent)
            Text(line.text).font(.subheadline).foregroundStyle(Style.ink).multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            Image(systemName: "scope").font(.caption).foregroundStyle(Style.accent)
        }
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func pageActions(_ page: OutlinePage, chapterStart: Bool) -> some View {
        if !chapterStart {
            Button("从这里分章", systemImage: "scissors") {
                change(.start, page, title: page.chapterName ?? "")
            }
            .accessibilityIdentifier("outline.split.\(page.number)")
        }
        if page.boundary != .automatic {
            Button("恢复自动分章", systemImage: "arrow.counterclockwise") { change(.automatic, page) }
        }
    }

    private func change(_ boundary: ChapterBoundary, _ page: OutlinePage, title: String = "") {
        run { try await library.setChapter(boundary, at: page.id, title: title) }
    }

    private func rebuild(failedOnly: Bool) {
        run { try await library.rebuildOutline(in: book.id, failedOnly: failedOnly) }
    }

    private func locate(_ page: OutlinePage, line: OutlineLine? = nil) {
        guard let outline, outline.pages.contains(page), line.map({ page.location(of: $0) != nil }) ?? true
        else {
            issue = "原文已变更，请重新查看。"
            return
        }
        dismiss()
        if let source = line.flatMap({ page.location(of: $0) }) ?? page.source {
            library.locate(source)
        } else {
            library.open(book.id, pageID: page.id)
        }
    }

    private func refresh() async throws {
        let next = try await library.outline(for: book.id)
        try Task.checkCancellation()
        projection = UUID()
        outline = next
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await action() } catch { issue = error.localizedDescription }
        }
    }

    private func showing<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }
}

extension OutlinePage {
    fileprivate var explanation: String {
        switch state {
        case .empty: "写下第一笔后，这一页会自动整理。"
        case .unsupported: "当前系统无法识别手写文字。"
        case .excluded: "标注此页或选择补齐整本教材。"
        case .unreadable: "还没找到可辨认的文字。"
        case .failed: "整理失败，可在目录顶部重试。"
        case .sample: "示例页不参与目录整理。"
        case .processing: "正在整理…"
        case .ready: "查看原页"
        }
    }
}

extension OutlineHit {
    fileprivate var explanation: String {
        switch kind {
        case .original: "原文命中"
        case .description: "章名或摘要命中"
        case .partial: "部分词语匹配"
        case .related(let from, let terms): "与第 \(from) 页相关 · " + terms.joined(separator: " · ")
        case .adjacent(let page): "第 \(page) 页的相邻原文"
        }
    }
}

extension RelatedPage {
    fileprivate var explanation: String {
        switch reason {
        case .deepSeek: "DeepSeek 分组"
        case .expression: "笔记中的对照写法"
        case .nearby: "相邻页线索"
        case .shared: "共同字词"
        }
    }
}
