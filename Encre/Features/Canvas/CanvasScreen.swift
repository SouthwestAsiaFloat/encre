import EncreCore
import PencilKit
import SwiftUI
import UniformTypeIdentifiers

struct CanvasScreen: View {
    @Bindable var library: Library
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("pencilOnly") private var pencilOnly = UIPencilInteraction.prefersPencilOnlyDrawing
    @State private var ink = Ink()
    @State private var editor: BookEditor?
    @State private var sidebar: Bool?
    @State private var jump = false
    @State private var learning = false
    @State private var outline = false

    var body: some View {
        GeometryReader { size in
            let wide = size.size.width >= 1024
            let visible = sidebar ?? wide
            let shelf = Bookshelf(
                library: library, editor: $editor, close: { sidebar = false },
                selected: { if !wide { sidebar = false } }
            )
            .frame(width: min(286, size.size.width * 0.9))
            HStack(spacing: 0) {
                if visible && wide {
                    shelf
                    Divider()
                }
                VStack(spacing: 0) {
                    header(showLogo: !visible, showSidebar: !visible || !wide)
                    Divider()
                    if let page = library.page {
                        WritingTools(page: page, ink: $ink)
                        Divider()
                        if page.isSample {
                            StudyRibbon(page: page, model: library.study) { openStudy() }
                        }
                        PencilCanvas(page: page, paper: library.paper, ink: ink, pencilOnly: pencilOnly)
                            .id(ObjectIdentifier(page))
                            .background(Style.desk)
                            // The iPad study sheet leaves both edges of the answer visible.
                            // Cover the paper without detaching the live canvas or losing zoom.
                            .accessibilityHidden(learning)
                            .overlay { if learning { Style.desk } }
                            .overlay(alignment: .top) { failure(page) }
                        Divider()
                        footer(page)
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
        .onChange(of: scenePhase) { _, phase in library.page?.sceneActivityChanged(isActive: phase == .active)
        }
        .fileImporter(isPresented: $library.importing, allowedContentTypes: [.pdf]) { result in
            do { library.importPDF(try result.get()) } catch { library.issue = error.localizedDescription }
        }
        .sheet(item: $library.export) { export in PDFShareSheet(export: export) }
        .sheet(isPresented: $learning) { StudyHub(model: library.study, library: library) }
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

    private func header(showLogo: Bool, showSidebar: Bool) -> some View {
        HStack(spacing: 8) {
            if showSidebar {
                Button {
                    sidebar = true
                } label: {
                    symbol("sidebar.left")
                }
                .accessibilityLabel("笔记本列表").accessibilityIdentifier("library")
            }
            if let book = library.book, let page = library.page {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 18) {
                        if showLogo {
                            Style.wordmark
                            Divider().frame(height: 22)
                        }
                        title(book).fixedSize()
                    }
                    title(book)
                }
                Spacer(minLength: 0)
                if !page.isSample, page.highlight != nil {
                    Button("取消定位", systemImage: "xmark.circle.fill") { page.highlight = nil }
                        .font(.subheadline).foregroundStyle(Style.accent)
                        .frame(minHeight: 40).accessibilityIdentifier("ink.clearSource")
                } else {
                    status(page).layoutPriority(-1)
                }
                Button {
                    library.prepareOutline { outline = true }
                } label: {
                    symbol("list.bullet.indent")
                }
                .accessibilityLabel("笔记目录").accessibilityIdentifier("outline")
                studyButton
                Button {
                    library.exportBook()
                } label: {
                    symbol("square.and.arrow.up")
                }
                .accessibilityLabel("导出整本 PDF").accessibilityIdentifier("export")
                Menu {
                    Button("新建笔记本", systemImage: "plus") { editor = .new }
                    Button("导入 PDF 教材", systemImage: "doc.badge.plus") { library.importing = true }
                        .accessibilityIdentifier("pdf.import")
                    Button("重命名", systemImage: "pencil") { editor = .rename(book) }
                    Button("归档笔记本", systemImage: "archivebox") { library.archive(book) }
                    Divider()
                    Toggle("仅用 Apple Pencil 书写", isOn: $pencilOnly)
                    if !page.isSample, library.handwritingRule != nil, page.status == .saved {
                        Button("重新识别本页", systemImage: "text.viewfinder") { library.reindexPage() }
                            .accessibilityIdentifier("ink.reindex")
                    }
                    Menu("缩放", systemImage: "magnifyingglass") { zoomChoices(page) }
                    Button("导出整本 PDF", systemImage: "doc.richtext") { library.exportBook() }
                } label: {
                    symbol("ellipsis.circle")
                }
                .accessibilityLabel("笔记本选项").accessibilityIdentifier("options")
            } else {
                if showLogo { Style.wordmark }
                Spacer()
                studyButton
            }
        }
        .padding(.horizontal, 12).frame(minHeight: 58)
    }

    private func openStudy() {
        library.prepareStudy { learning = true }
    }

    private var studyButton: some View {
        Button(action: openStudy) {
            HStack(spacing: 5) {
                Image(systemName: library.access.provider == nil ? "rectangle.stack" : "icloud")
                ViewThatFits {
                    Text(library.access.provider?.name ?? "学习").fixedSize()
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
        Button("适合宽度") { page.zoom(to: 1) }
        Button("150%") { page.zoom(to: 1.5) }
        Button("200%") { page.zoom(to: 2) }
        Button("300%") { page.zoom(to: 3) }
    }

    @ViewBuilder private var paperMenu: some View {
        if library.page?.background != nil {
            Label("PDF", systemImage: "doc.richtext").font(.subheadline).foregroundStyle(.secondary)
                .accessibilityIdentifier("pdf.page")
        } else {
            Menu {
                ForEach(Paper.allCases, id: \.self) { paper in
                    Button {
                        library.changePaper(paper)
                    } label: {
                        Label(paper.name, systemImage: library.paper == paper ? "checkmark" : paper.symbol)
                    }
                }
            } label: {
                ViewThatFits {
                    Label(library.paper.name, systemImage: library.paper.symbol).fixedSize()
                    Image(systemName: library.paper.symbol)
                }
                .frame(minWidth: 40, minHeight: 44)
            }
            .accessibilityLabel("更换纸张").accessibilityIdentifier("paper")
        }
    }

    private func footer(_ page: CanvasPage) -> some View {
        HStack(spacing: 2) {
            ViewThatFits {
                HStack(spacing: 16) {
                    paperMenu
                    Menu {
                        zoomChoices(page)
                    } label: {
                        symbol("magnifyingglass")
                    }
                    .accessibilityLabel("缩放").accessibilityIdentifier("zoom")
                }.fixedSize()
                paperMenu
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                go(library.index - 1)
            } label: {
                symbol("chevron.left")
            }
            .opacity(library.index == 0 ? 0.3 : 1)
            .disabled(library.index == 0).accessibilityLabel("上一页").accessibilityIdentifier("previous")
            Button {
                jump = true
            } label: {
                Text("\(library.index + 1) / \(library.pages.count)").font(
                    .subheadline.monospacedDigit().weight(.medium)
                )
                .frame(minWidth: 64, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("跳转页码").accessibilityIdentifier("jump")
            .popover(isPresented: $jump) {
                List(Array(library.pages.enumerated()), id: \.element.id) { index, item in
                    Button {
                        jump = false
                        if page.id != item.id { go(index) }
                    } label: {
                        HStack {
                            Label("第 \(index+1) 页", systemImage: item.paper.symbol)
                            Spacer()
                            if page.id == item.id { Image(systemName: "checkmark") }
                        }
                    }
                }
                .frame(minWidth: 240, minHeight: 240)
            }
            Button {
                go(library.index + 1)
            } label: {
                symbol("chevron.right")
            }
            .opacity(library.index + 1 == library.pages.count ? 0.3 : 1)
            .disabled(library.index + 1 == library.pages.count).accessibilityLabel("下一页")
            .accessibilityIdentifier(
                "next")
            Button {
                library.addPage()
            } label: {
                ViewThatFits {
                    Label("加页", systemImage: "plus").fixedSize()
                    Image(systemName: "plus")
                }
                .frame(minWidth: 40, minHeight: 44)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityIdentifier("addPage")
        }
        .font(.subheadline.weight(.medium)).padding(.horizontal, 18).frame(minHeight: 50)
    }

    private func go(_ index: Int) {
        guard let id = library.currentID, library.pages.indices.contains(index) else { return }
        library.open(id, pageID: library.pages[index].id)
    }
}

private struct WritingTools: View {
    let page: CanvasPage
    @Binding var ink: Ink

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls.fixedSize()
            ScrollView(.horizontal, showsIndicators: false) { controls }.frame(height: 48)
        }
        .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 56)
    }

    private var controls: some View {
        HStack(spacing: 4) {
            Button {
                page.undo()
            } label: {
                icon("arrow.uturn.backward")
            }
            .disabled(!page.canUndo).accessibilityLabel("撤销").accessibilityIdentifier("undo")
            Button {
                page.redo()
            } label: {
                icon("arrow.uturn.forward")
            }
            .disabled(!page.canRedo).accessibilityLabel("重做").accessibilityIdentifier("redo")
            separator
            ForEach(CanvasTool.allCases, id: \.self) { tool in
                Button {
                    ink.tool = tool
                } label: {
                    icon(tool.icon)
                        .foregroundStyle(ink.tool == tool ? Style.accent : Style.ink)
                        .background(ink.tool == tool ? Style.tint : .clear, in: .rect(cornerRadius: 12))
                }
                .accessibilityLabel(tool.rawValue)
                .accessibilityAddTraits(ink.tool == tool ? .isSelected : [])
            }
            Menu {
                ForEach(0..<3) { i in
                    Button {
                        ink.weight = i
                    } label: {
                        Label(["细", "中", "粗"][i], systemImage: ink.weight == i ? "checkmark" : "circle")
                    }
                }
            } label: {
                Image(systemName: "lineweight").frame(width: 42, height: 42)
            }
            .accessibilityLabel("笔画粗细")
            separator
            ForEach(Ink.colors.indices, id: \.self) { index in
                let color = Color(uiColor: Ink.colors[index].1)
                let selected = ink.colorIndex == index && (ink.tool == .pen || ink.tool == .marker)
                Button {
                    ink.selectColor(index)
                } label: {
                    Circle().fill(color).frame(width: 22, height: 22)
                        .padding(3).overlay { Circle().stroke(selected ? color : .clear, lineWidth: 2) }
                        .frame(width: 38, height: 42).contentShape(Rectangle())
                }
                .accessibilityLabel(Ink.colors[index].0)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .buttonStyle(.plain)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 19, weight: .medium))
            .frame(width: 42, height: 42).contentShape(Rectangle())
    }
    private var separator: some View { Divider().frame(height: 22).padding(.horizontal, 8) }
}
