import EncreCore
import SwiftUI

enum Style {
    static let ink = Color(red: 0.10, green: 0.17, blue: 0.21)
    static let accent = Color(red: 0.02, green: 0.42, blue: 0.38)
    static let tint = Color(red: 0.88, green: 0.94, blue: 0.92)
    static let desk = Color(red: 0.92, green: 0.93, blue: 0.93)
    static let sidebar = Color(red: 0.975, green: 0.976, blue: 0.967)

    static var wordmark: some View {
        Text("Encre").font(.system(size: 27, weight: .semibold, design: .serif).italic())
            .tracking(-1.1).foregroundStyle(ink)
    }
}

enum BookEditor: Identifiable {
    case new
    case rename(Notebook)

    var id: Int64 {
        if case .rename(let book) = self { return book.id }
        return 0
    }
}

struct Bookshelf: View {
    let library: Library
    @Binding var editor: BookEditor?
    let close: () -> Void
    let selected: () -> Void
    let settings: () -> Void
    @State private var query = ""
    @FocusState private var searching: Bool
    @State private var archived = false

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var searchInk: Bool { !archived && library.handwritingRule != nil }

    private var results: [Notebook] {
        library.books.filter {
            $0.archived == archived && (term.isEmpty || $0.title.localizedStandardContains(term))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Style.wordmark
                Spacer()
                Button("设置", systemImage: "gearshape") {
                    searching = false
                    settings()
                }.labelStyle(.iconOnly).frame(width: 38, height: 40).accessibilityIdentifier("shelf.settings")
                Button("关闭侧栏", systemImage: "sidebar.left", action: close)
                    .labelStyle(.iconOnly).frame(width: 38, height: 40)
            }
            .padding(.top, 8)
            HStack(spacing: 8) {
                Button {
                    searching = false
                    query = ""
                    archived = false
                    editor = .new
                } label: {
                    Label("新建笔记本", systemImage: "plus").font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("book.new")

                Button {
                    searching = false
                    selected()
                    library.insertOffset = nil
                    library.importing = true
                } label: {
                    Label("导入 PDF", systemImage: "doc.badge.plus")
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 34)
                }
                .buttonStyle(.bordered).accessibilityLabel("导入 PDF 教材").accessibilityIdentifier("book.import")
            }
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(searchInk ? "搜索笔记本或手写正文" : "搜索笔记本", text: $query)
                    .accessibilityIdentifier("搜索笔记本")
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($searching)
                    .submitLabel(.search)
                    .onSubmit { searching = false }
                if !query.isEmpty {
                    Button("清空", systemImage: "xmark.circle.fill") {
                        query = ""
                        searching = false
                    }.labelStyle(.iconOnly)
                }
            }
            .font(.subheadline).padding(11)
            .background(Color.black.opacity(0.045), in: .rect(cornerRadius: 12))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    if !term.isEmpty && !archived {
                        if searchInk {
                            HandwritingResults(library: library, query: term) { source in
                                searching = false
                                library.locate(source)
                                selected()
                            }
                            .id(term)
                            Divider().padding(.vertical, 8)
                        } else {
                            Text("手写正文搜索需要 iPadOS 27 及可用的识别语言。")
                                .font(.footnote).foregroundStyle(.secondary).padding(.bottom, 8)
                                .accessibilityIdentifier("ink.unavailable")
                        }
                    }
                    HStack {
                        Text(archived ? "已归档" : term.isEmpty ? "最近打开" : "笔记本")
                        Spacer()
                        Text(results.count.formatted()).monospacedDigit()
                    }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.bottom, 5)
                    if results.isEmpty {
                        Text(term.isEmpty ? (archived ? "还没有归档笔记" : "还没有笔记本") : "没有匹配的笔记本")
                            .font(.subheadline).foregroundStyle(.secondary).padding(.top, 28)
                    }
                    ForEach(results) { book in
                        HStack(spacing: 4) {
                            Button {
                                if book.archived {
                                    library.archive(book)
                                    archived = false
                                } else if book.id != library.currentID {
                                    library.open(book.id)
                                }
                                searching = false
                                selected()
                            } label: {
                                HStack(spacing: 12) {
                                    cover(book.id)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(book.title).font(.body.weight(.medium)).lineLimit(2)
                                        HStack(spacing: 5) {
                                            if book.archived {
                                                Text("恢复并打开")
                                            } else {
                                                Text(book.modified, format: .dateTime.month().day())
                                            }
                                            Text("· \(book.pageCount) 页")
                                        }
                                        .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).accessibilityIdentifier("book.\(book.id)")
                            Menu {
                                Button("重命名", systemImage: "pencil") { editor = .rename(book) }
                                Button(book.archived ? "恢复并打开" : "归档", systemImage: "archivebox") {
                                    library.archive(book)
                                    if book.archived {
                                        archived = false
                                        selected()
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis").frame(width: 32, height: 44)
                            }
                            .accessibilityLabel("管理\(book.title)")
                        }
                        .padding(.leading, 11).padding(.trailing, 5).padding(.vertical, 10)
                        .background(
                            library.currentID == book.id ? Style.tint : Color.clear,
                            in: .rect(cornerRadius: 12))
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: searchInk && !term.isEmpty, initial: true) { _, active in
                if active { library.prepareSearch() }
            }
            Divider()
            Button {
                archived.toggle()
                searching = false
                query = ""
            } label: {
                Label(archived ? "返回笔记本" : "已归档", systemImage: archived ? "books.vertical" : "archivebox")
                    .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 42).contentShape(Rectangle())
            }
            .accessibilityIdentifier("book.archives")
        }
        .foregroundStyle(Style.ink)
        .padding(.horizontal, 16).padding(.bottom, 8)
        .background(Style.sidebar.ignoresSafeArea())
    }

    private func cover(_ id: Int64) -> some View {
        let colors: [Color] = [Style.accent, .indigo, .brown, .orange, .blue, .purple]
        return RoundedRectangle(cornerRadius: 4)
            .fill(colors[Int(id - 1) % colors.count].gradient)
            .frame(width: 34, height: 44)
            .overlay(alignment: .leading) {
                Rectangle().fill(.black.opacity(0.14)).frame(width: 2).padding(.leading, 5)
            }
            .overlay(alignment: .topTrailing) {
                Rectangle().fill(.white.opacity(0.76)).frame(width: 16, height: 5).padding(.top, 10).padding(
                    .trailing, 5)
            }
            .accessibilityHidden(true)
    }
}

private struct HandwritingResults: View {
    let library: Library
    let query: String
    let select: (SourceLocation) -> Void
    @State private var result: HandwritingSearch?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("手写正文", systemImage: "pencil.line")
                Spacer()
                if let result { Text(result.matches.count.formatted()).monospacedDigit() }
            }
            .font(.subheadline.weight(.semibold)).foregroundStyle(Style.accent)
            if failed {
                Button("读取失败，点按重试") { library.retrySearch() }
            } else if let result {
                if result.pendingPages > 0 {
                    Label("正在本机识别 · \(result.pendingPages) 页", systemImage: "clock")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("ink.pending")
                }
                if result.failedPages > 0 {
                    Button("\(result.failedPages) 页识别失败，点按重试") { library.retrySearch() }
                        .font(.footnote).foregroundStyle(Style.accent)
                }
                if result.matches.isEmpty && result.pendingPages == 0 && result.failedPages == 0 {
                    Text("没有匹配的手写正文").font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("ink.empty")
                }
                ForEach(result.matches) { match in
                    Button {
                        select(match.source)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(excerpt(match.text)).font(.body).lineLimit(3)
                            HStack(spacing: 5) {
                                Text(match.source.notebookTitle).lineLimit(1).truncationMode(.middle)
                                Text("· 第 \(match.source.pageNumber) 页").fixedSize()
                                Spacer(minLength: 0)
                                Image(systemName: "arrow.up.right")
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(11).background(.white, in: .rect(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ink.hit.\(match.id)")
                    .accessibilityHint("打开笔记并标出原文")
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: library.searchRevision) {
            do {
                if result == nil { try await Task.sleep(for: .milliseconds(120)) }
                let next = try await library.search(query)
                try Task.checkCancellation()
                result = next
                failed = false
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func excerpt(_ text: String) -> AttributedString {
        var value = AttributedString(text)
        if let range = value.range(
            of: query, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
        {
            value[range].foregroundColor = Style.accent
            value[range].font = .body.bold()
        }
        return value
    }
}

struct BookForm: View {
    let editor: BookEditor
    let library: Library
    let finish: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @AppStorage(EncreApp.preference("newBookPaper")) private var defaultPaper = Paper.dots
    @State private var paper = Paper.dots
    @FocusState private var focused: Bool
    private var cleaned: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section("笔记本名称") {
                    TextField("输入名称", text: $title)
                        .focused($focused).onSubmit { save() }.accessibilityIdentifier("book.title")
                }
                if case .new = editor {
                    Section("第一页纸张") {
                        Picker("纸张", selection: $paper) {
                            ForEach(Paper.allCases, id: \.self) { value in
                                Text(value.name).tag(value)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }
            }
            .navigationTitle(editor.id == 0 ? "新建笔记本" : "重命名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editor.id == 0 ? "创建" : "完成") { save() }
                        .disabled(cleaned.isEmpty).accessibilityIdentifier("book.confirm")
                }
            }
            .onAppear {
                if case .rename(let book) = editor { title = book.title } else { paper = defaultPaper }
                focused = true
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() {
        guard !cleaned.isEmpty else { return }
        switch editor {
        case .new: library.create(title: cleaned, paper: paper)
        case .rename(let book): library.rename(book.id, title: cleaned)
        }
        dismiss()
        finish()
    }
}
