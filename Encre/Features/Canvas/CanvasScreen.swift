import EncreCore
import PencilKit
import SwiftUI
import UniformTypeIdentifiers

struct CanvasScreen: View {
    @Bindable var library: Library
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(EncreApp.preference("pencilOnly")) private var pencilOnly = UIPencilInteraction.prefersPencilOnlyDrawing
    @State private var ink = Ink.restore()
    @State private var reading = false
    @State private var focus = false
    @State private var rail = false
    @State private var clear = false
    @State private var editor: BookEditor?
    @State private var sidebar: Bool?
    @State private var learning = false
    @State private var outline = false
    @State private var settings = false
    @State private var studyAfterSettings = false
    @State private var explicitStudy = false

    var body: some View {
        GeometryReader { size in
            let wide = size.size.width >= 1024
            let visible = !focus && (sidebar ?? false)
            let shelf = Bookshelf(
                library: library, editor: $editor, close: { sidebar = false },
                selected: { if !wide { sidebar = false } },
                settings: {
                    if !wide { sidebar = false }
                    settings = true
                }
            )
            .frame(width: min(286, size.size.width * 0.9))
            HStack(spacing: 0) {
                if visible && wide {
                    shelf
                    Divider()
                }
                VStack(spacing: 0) {
                    if !focus {
                        header(showSidebar: !visible || !wide)
                        Divider()
                    }
                    if let page = library.page {
                        if !reading {
                            HStack(spacing: 0) {
                                WritingTools(page: page, ink: $ink)
                                if focus {
                                    Button {
                                        focus = false
                                    } label: {
                                        symbol("arrow.down.right.and.arrow.up.left")
                                    }
                                    .accessibilityLabel("退出专注书写")
                                }
                            }
                            Divider()
                        }
                        if page.isSample && !focus {
                            StudyRibbon(page: page, model: library.study) { openStudy() }
                        }
                        HStack(spacing: 0) {
                            if rail && !focus {
                                PageRail(library: library) { rail = false }
                                Divider()
                            }
                            PencilCanvas(library: library, ink: $ink, pencilOnly: pencilOnly, reading: reading)
                                .background(Style.desk)
                                .accessibilityHidden(learning)
                                .overlay { if learning { Style.desk } }
                                .overlay(alignment: .top) { failure(page) }
                                .overlay(alignment: .bottomTrailing) {
                                    if !focus && !learning { navigation(page) }
                                }
                        }
                    } else if !library.loaded && library.busy {
                        Spacer()
                        ProgressView()
                        Spacer()
                    } else {
                        ContentUnavailableView {
                            Label("打开笔记本", systemImage: "books.vertical")
                        } description: {
                            Text("从侧栏选择笔记本，或新建一本开始书写。")
                        } actions: {
                            Button("新建笔记本") { editor = .new }.buttonStyle(.borderedProminent).foregroundStyle(
                                .white)
                            Button("重新加载") { library.start() }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.white.ignoresSafeArea())
            }
            .overlay(alignment: .leading) {
                if visible && !wide {
                    ZStack(alignment: .leading) {
                        Color.black.opacity(0.18).ignoresSafeArea().onTapGesture { sidebar = false }
                        shelf.compositingGroup().shadow(color: .black.opacity(0.13), radius: 12, x: 4)
                    }
                }
            }
            .allowsHitTesting(!library.busy)
            .overlay {
                if library.busy && library.page != nil {
                    ProgressView().padding().background(.regularMaterial, in: .circle)
                }
            }
            .sheet(item: $editor) { mode in
                BookForm(editor: mode, library: library) {
                    if !wide { sidebar = false }
                }
            }
        }
        .foregroundStyle(Style.ink)
        .task { if !library.loaded { library.start() } }
        .onChange(of: scenePhase) { _, phase in library.activity(phase == .active)
        }
        .fileImporter(isPresented: $library.importing, allowedContentTypes: [.pdf]) { result in
            defer { library.insertOffset = nil }
            do {
                let url = try result.get()
                if let offset = library.insertOffset {
                    library.preparePDF(url, at: offset)
                } else {
                    library.importPDF(url)
                }
            } catch CocoaError.userCancelled {
            } catch { library.issue = error.localizedDescription }
        }
        .sheet(item: $library.imported) { selection in
            InsertRange(selection: selection, library: library)
        }
        .onChange(of: ink) { _, profile in
            if let bytes = try? JSONEncoder().encode(profile) {
                UserDefaults.standard.set(bytes, forKey: Ink.storageKey)
            }
        }
        .confirmationDialog("清空本页笔迹？", isPresented: $clear, titleVisibility: .visible) {
            Button("清空笔迹", role: .destructive) { library.page?.clear() }
        } message: {
            Text("保留纸张和教材背景。可在当前页撤销。")
        }
        .sheet(item: $library.export) { export in PDFShareSheet(export: export) }
        .sheet(isPresented: $settings, onDismiss: {
            if studyAfterSettings { studyAfterSettings = false; openStudy(explicit: true) }
        }) {
            SettingsScreen(library: library, entry: .general, ink: $ink) { studyAfterSettings = true }
        }
        .sheet(isPresented: $learning, onDismiss: { library.endSession() }) {
            StudyHub(model: library.study, library: library, explicitStudy: explicitStudy)
        }
        .sheet(isPresented: $outline) {
            if let book = library.book {
                NotebookOutlineView(library: library, book: book)
            }
        }
        .alert(
            "操作未完成",
            isPresented: Binding(
                get: { library.issue != nil },
                set: { if !$0 { library.issue = nil } })
        ) {
            Button("好") { library.issue = nil }
        } message: {
            Text(library.issue ?? "")
        }
    }

    private func header(showSidebar: Bool) -> some View {
        HStack(spacing: 3) {
            if showSidebar {
                Button {
                    sidebar = true
                } label: {
                    symbol("sidebar.left")
                }
                .accessibilityLabel("笔记本列表").accessibilityIdentifier("library")
            }
            if let book = library.book, let page = library.page {
                Button {
                    rail.toggle()
                } label: {
                    symbol("rectangle.split.2x1").foregroundStyle(rail ? Style.accent : Style.ink)
                }.accessibilityLabel("页面缩略图").accessibilityIdentifier("pages")
                title(book)

                Spacer(minLength: 0)
                if !page.isSample, page.highlight != nil {
                    Button("取消定位", systemImage: "xmark.circle.fill") { page.highlight = nil }
                        .font(.subheadline).foregroundStyle(Style.accent)
                        .frame(minHeight: 40).accessibilityIdentifier("ink.clearSource")
                } else {
                    status(page).layoutPriority(-1)
                }
                PageControls(library: library)
                Button {
                    reading.toggle()
                } label: {
                    symbol(reading ? "book.fill" : "book").foregroundStyle(reading ? Style.accent : Style.ink)
                }.accessibilityLabel(reading ? "继续书写" : "阅读模式").accessibilityIdentifier("reading")
                Button {
                    library.prepareOutline { outline = true }
                } label: {
                    symbol("list.bullet.indent")
                }
                .accessibilityLabel("笔记目录").accessibilityIdentifier("outline")
                studyButton
                Button {
                    reading = false
                    focus = true
                } label: {
                    symbol("arrow.up.left.and.arrow.down.right")
                }.accessibilityLabel("专注书写").accessibilityIdentifier("focus")
                Menu {
                    Button("清空本页笔迹", systemImage: "eraser") { clear = true }.disabled(reading)
                    Button("新建笔记本", systemImage: "plus") { editor = .new }
                    Button("导入 PDF 教材", systemImage: "doc.badge.plus") {
                        library.insertOffset = nil
                        library.importing = true
                    }
                    .accessibilityIdentifier("pdf.import")
                    Button("重命名", systemImage: "pencil") { editor = .rename(book) }
                    Button("归档笔记本", systemImage: "archivebox") { library.archive(book) }
                    Divider()
                    Button("设置", systemImage: "gearshape") { settings = true }
                        .accessibilityIdentifier("app.settings")
                    if !page.isSample, library.handwritingRule != nil, page.status == .saved {
                        Button("重新识别本页", systemImage: "text.viewfinder") { library.reindexPage() }
                            .accessibilityIdentifier("ink.reindex")
                    }
                    Menu("缩放", systemImage: "magnifyingglass") { zoomChoices(page) }
                    Button("导出整本 PDF", systemImage: "doc.richtext") { library.exportBook() }
                        .accessibilityIdentifier("export")
                } label: {
                    symbol("ellipsis.circle")
                }
                .accessibilityLabel("笔记本选项").accessibilityIdentifier("options")
            } else {
                Style.wordmark
                Spacer()
                Button { settings = true } label: { symbol("gearshape") }
                    .accessibilityLabel("设置").accessibilityIdentifier("app.settings")
                studyButton
            }
        }
        .padding(.horizontal, 12).frame(minHeight: 50)
    }

    private func openStudy(explicit: Bool = false) {
        library.prepareStudy { explicitStudy = explicit; learning = true }
    }

    private var studyButton: some View {
        Button(action: { openStudy() }) {
            HStack(spacing: 5) {
                Image(systemName: library.access.provider == nil ? "rectangle.stack" : "icloud")
                ViewThatFits {
                    Text("学习").fixedSize()
                    Color.clear.frame(width: 0)
                }
                TimelineView(.periodic(from: .now, by: 5)) { tick in
                    let overview = library.study.overview
                    let due = overview?.cards.filter { $0.isDue(at: tick.date) }.count ?? 0
                    let count = due > 0 ? due : overview?.suggestions.count ?? 0
                    if count > 0 {
                        Text(String(count)).font(.caption.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 6).frame(minHeight: 20).background(Style.accent, in: .capsule)
                    }
                }
            }
            .font(.subheadline.weight(.semibold)).foregroundStyle(Style.accent)
            .padding(.horizontal, 11).frame(minHeight: 34).background(Style.tint, in: .capsule)
        }
        .accessibilityLabel(library.access.provider.map { "学习 · 云端出题 · " + $0.name } ?? "学习")
        .accessibilityIdentifier("study")
    }

    private func title(_ book: Notebook) -> some View {
        Button {
            editor = .rename(book)
        } label: {
            Text(book.title).font(.headline).lineLimit(1).truncationMode(.middle)
        }
        .buttonStyle(.plain).accessibilityHint("点按重命名").accessibilityIdentifier("current.title")
    }

    @ViewBuilder private func status(_ page: CanvasPage) -> some View {
        Group {
            switch page.status {
            case .blank: Label(page.background == nil ? "空白页" : "教材已存到本机", systemImage: "doc")
            case .saving: Label("正在保存", systemImage: "arrow.triangle.2.circlepath")
            case .saved: Label("已保存到本机", systemImage: "checkmark.circle").foregroundStyle(Style.accent)
            case .failed: Label("尚未保存", systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
        }
        .font(.caption).lineLimit(1).foregroundStyle(.secondary)
    }

    @ViewBuilder private func failure(_ page: CanvasPage) -> some View {
        if case .failed(let message) = page.status {
            HStack {
                Text(message).font(.footnote)
                Button("重试保存") { page.saveIfNeeded() }
            }
            .padding().background(.regularMaterial, in: .rect(cornerRadius: 14)).padding()
        }
    }

    private func symbol(_ image: String) -> some View {
        Image(systemName: image).font(.system(size: 19, weight: .medium))
            .frame(width: 40, height: 44).contentShape(Rectangle())
    }

    @ViewBuilder private func zoomChoices(_ page: CanvasPage) -> some View {
        Button("显示整页") { page.viewport?.fitPage() }
        Button("适合宽度") { page.zoom(to: 1) }
        Button("150%") { page.zoom(to: 1.5) }
        Button("200%") { page.zoom(to: 2) }
        Button("300%") { page.zoom(to: 3) }
        Button("400%") { page.zoom(to: 4) }
    }

    private func navigation(_ page: CanvasPage) -> some View {
        HStack(spacing: 0) {
            Menu {
                zoomChoices(page)
            } label: {
                symbol("magnifyingglass")
            }
            .accessibilityLabel("缩放").accessibilityIdentifier("zoom")
            Divider().frame(height: 16)
            Button {
                go(library.index - 1)
            } label: {
                symbol("chevron.left")
            }
            .disabled(library.index == 0).accessibilityLabel("上一页").accessibilityIdentifier("previous")
            Button {
                rail.toggle()
            } label: {
                Text("\(library.index + 1) / \(library.pages.count)").monospacedDigit()
                    .frame(minWidth: 50, minHeight: 44)
            }.accessibilityLabel("页面导航").accessibilityIdentifier("jump")
            Button {
                go(library.index + 1)
            } label: {
                symbol("chevron.right")
            }
            .disabled(library.index + 1 >= library.pages.count).accessibilityLabel("下一页")
            .accessibilityIdentifier("next")
        }
        .font(.subheadline.weight(.medium)).padding(.horizontal, 4)
        .background(.regularMaterial, in: .capsule)
        .shadow(color: .black.opacity(0.10), radius: 5, y: 1).padding(12)
    }

    private func go(_ index: Int) {
        guard let id = library.currentID, library.pages.indices.contains(index) else { return }
        library.open(id, pageID: library.pages[index].id)
    }
}
