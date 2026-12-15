import EncreCore
import PencilKit
import PhotosUI
import SwiftUI

struct ImportSelection: Identifiable {
    let id = UUID()
    let book: Int64
    let offset: Int
    let name: String
    let data: Data
    let count: Int
}

struct InsertRange: View {
    let selection: ImportSelection
    let library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var start = 1
    @State private var end = 1
    @State private var all = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(selection.name)
                    Picker("导入范围", selection: $all) {
                        Text("全部 \(selection.count) 页").tag(true)
                        Text("选择页码").tag(false)
                    }.pickerStyle(.segmented)
                    if !all {
                        Picker("起始页", selection: $start) {
                            ForEach(1...selection.count, id: \.self) { Text("\($0)").tag($0) }
                        }.onChange(of: start) { _, value in end = max(end, value) }
                        Picker("结束页", selection: $end) {
                            ForEach(start...selection.count, id: \.self) { Text("\($0)").tag($0) }
                        }
                    }
                } footer: {
                    Text("从笔记第 \(selection.offset+1) 页开始插入。原件保存在本机。")
                }
            }
            .navigationTitle("导入 PDF")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("插入") {
                        dismiss()
                        library.insert(selection, range: all ? 0..<selection.count : (start - 1)..<max(start, end))
                    }
                }
            }
        }.onAppear { end = selection.count }
    }
}

struct PageControls: View {
    @Bindable var library: Library
    @State private var before = false
    @State private var add = false
    @State private var template = false
    @State private var selection: PhotosPickerItem?
    @State private var photos = false
    @State private var photoOffset = 0
    private var offset: Int { library.index + (before ? 0 : 1) }

    var body: some View {
        HStack(spacing: 2) {
            if let page = library.page, page.background != nil {
                Text(library.pages[library.index].isPhoto ? "照片" : "PDF")
                    .font(.caption.bold()).foregroundStyle(.secondary)
                    .frame(minWidth: 42).accessibilityIdentifier("pdf.page")
            } else {
                Button {
                    template = true
                } label: {
                    Image(systemName: library.paper.symbol).frame(width: 40, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("更换本页纸张").accessibilityIdentifier("paper")
                    .popover(isPresented: $template) {
                        TemplatePicker(initial: library.pageStyle) { value, useDefault in
                            library.changePaper(value, makeDefault: useDefault)
                        }
                    }
            }
            Button {
                before = false
                add = true
            } label: {
                Image(systemName: "doc.badge.plus").frame(width: 40, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("添加页面").accessibilityIdentifier("addPage")
            .popover(isPresented: $add) { insertion }
        }
        .font(.system(size: 19, weight: .medium))
        .photosPicker(isPresented: $photos, selection: $selection, matching: .images)
        .onChange(of: selection) { _, picked in
            guard let picked else { return }
            selection = nil
            library.insertPhoto(at: photoOffset) {
                guard let data = try await picked.loadTransferable(type: Data.self) else {
                    throw Textbook.Failure.noPage
                }
                return data
            }
        }
    }

    private var insertion: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("添加页面").font(.headline)
            Picker("插入位置", selection: $before) {
                Text("第 \(library.index+1) 页之前").tag(true)
                Text("第 \(library.index+1) 页之后").tag(false)
            }.pickerStyle(.segmented)
            let style = library.page?.background == nil ? library.pageStyle : library.defaultStyle
            Button {
                add = false
                library.addPage(at: offset, style: style)
            } label: {
                row(
                    library.page?.background == nil ? "与本页相同的纸张" : "使用默认纸张",
                    style.paper.symbol, style.paper.name)
            }.accessibilityIdentifier("insert.same")
            if style != library.defaultStyle {
                Button {
                    add = false
                    library.addPage(at: offset, style: library.defaultStyle)
                } label: {
                    row("使用默认纸张", library.defaultStyle.paper.symbol, library.defaultStyle.paper.name)
                }
            }
            Menu {
                ForEach(Paper.allCases, id: \.self) { paper in
                    Button(paper.name, systemImage: paper.symbol) {
                        var value = library.defaultStyle
                        value.paper = paper
                        add = false
                        library.addPage(at: offset, style: value)
                    }
                }
            } label: {
                row("选择纸张模板", "square.grid.2x2", "›")
            }
            Divider()
            Button {
                library.insertOffset = offset
                add = false
                library.importing = true
            } label: {
                row("导入 PDF", "doc.richtext", "可选页码")
            }
            .accessibilityIdentifier("insert.pdf")
            Button {
                photoOffset = offset
                add = false
                photos = true
            } label: {
                row("从相册添加", "photo", "整页背景")
            }
            .accessibilityIdentifier("insert.photo")
        }
        .buttonStyle(.plain).font(.body).padding(18).frame(width: 318)
    }

    private func row(_ title: String, _ icon: String, _ hint: String) -> some View {
        HStack {
            Image(systemName: icon).foregroundStyle(Style.accent).frame(width: 26)
            Text(title)
            Spacer()
            Text(hint).font(.subheadline).foregroundStyle(.secondary)
        }.frame(minHeight: 40).contentShape(Rectangle())
    }
}

private struct TemplatePicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var style: PaperStyle
    @State private var useDefault = false
    var apply: (PaperStyle, Bool) -> Void

    init(initial: PaperStyle, apply: @escaping (PaperStyle, Bool) -> Void) {
        _style = State(initialValue: initial)
        self.apply = apply
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("本页纸张").font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3)) {
                ForEach(Paper.allCases, id: \.self) { paper in
                    Button {
                        style.paper = paper
                    } label: {
                        VStack(spacing: 5) {
                            Canvas { context, size in
                                context.withCGContext { cg in
                                    cg.scaleBy(x: size.width / 530, y: size.height / 420)
                                    var preview = style
                                    preview.paper = paper
                                    preview.draw(in: cg)
                                }
                            }
                            .frame(width: 68, height: 54)
                            .overlay { RoundedRectangle(cornerRadius: 4).stroke(.gray.opacity(0.25)) }
                            Text(paper.name).font(.caption)
                        }.padding(8).background(
                            style.paper == paper ? Style.tint : .clear, in: .rect(cornerRadius: 10))
                    }
                    .accessibilityAddTraits(style.paper == paper ? .isSelected : [])
                }
            }
            HStack {
                ForEach([0xffffff, 0xfffdf3, 0xfff3cd, 0xedf6ee, 0xeff5ff] as [UInt32], id: \.self) { value in
                    Button {
                        style.rgb = value
                    } label: {
                        Circle().fill(Color(uiColor: UIColor(rgb: value))).frame(width: 28, height: 28)
                            .overlay { Circle().stroke(.gray.opacity(0.25)) }.padding(3)
                            .overlay { Circle().stroke(value == style.rgb ? Style.accent : .clear, lineWidth: 2) }
                    }.accessibilityLabel(String(format: "#%06X", value))
                }
                Spacer()
                ColorPicker(
                    "自定义纸色",
                    selection: Binding(
                        get: { Color(uiColor: UIColor(rgb: style.rgb)) },
                        set: { style.rgb = UIColor($0).rgb }), supportsOpacity: false
                ).labelsHidden()
            }
            if style.paper != .plain {
                Picker("间距", selection: $style.spacing) {
                    Text("紧凑").tag(PaperStyle.Spacing.tight)
                    Text("标准").tag(PaperStyle.Spacing.standard)
                    Text("宽松").tag(PaperStyle.Spacing.wide)
                }.pickerStyle(.segmented)
            }
            Toggle("同时设为新页默认纸张", isOn: $useDefault).font(.subheadline)
            Button {
                dismiss()
                apply(style, useDefault)
            } label: {
                Text("应用到本页").frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent).foregroundStyle(.white).accessibilityIdentifier("paper.apply")
        }.buttonStyle(.plain).padding(18).frame(width: 322)
    }
}

struct PageRail: View {
    let library: Library
    let close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("页面 \(library.pages.count)").font(.subheadline.weight(.semibold))
                Spacer()
                Button(action: close) { Image(systemName: "chevron.left").frame(width: 36, height: 44) }
                    .accessibilityLabel("收起页面导航")
            }.padding(.leading, 14)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 14) {
                        ForEach(Array(library.pages.enumerated()), id: \.element.id) { index, item in
                            let active = library.page?.id == item.id
                            VStack(spacing: 2) {
                                Button {
                                    if let book = library.currentID { library.open(book, pageID: item.id) }
                                } label: {
                                    PageThumbnail(
                                        library: library, item: item, revision: active ? library.searchRevision : 0
                                    )
                                    .padding(3).overlay {
                                        RoundedRectangle(cornerRadius: 5).stroke(
                                            active ? Style.accent : .clear, lineWidth: 2)
                                    }
                                }.accessibilityLabel("第 \(index+1) 页")
                                    .accessibilityValue(
                                        item.isPhoto ? "照片" : item.pdfIndex == nil ? item.paper.name : "PDF"
                                    )
                                    .accessibilityAddTraits(active ? .isSelected : [])
                                    .accessibilityIdentifier("page.\(index+1)")
                                HStack(spacing: 5) {
                                    Text("\(index+1)").fontWeight(.medium)
                                    Text(item.isPhoto ? "照片" : item.pdfIndex == nil ? item.paper.name : "PDF")
                                    if item.bookmarked { Image(systemName: "bookmark.fill") }
                                    Spacer()
                                    Menu {
                                        Button(item.bookmarked ? "移除书签" : "添加书签", systemImage: "bookmark") {
                                            library.toggleBookmark(item)
                                        }
                                        Button("前移一页", systemImage: "arrow.up") {
                                            library.move(item, to: index - 1)
                                        }.disabled(index == 0)
                                        Button("后移一页", systemImage: "arrow.down") {
                                            library.move(item, to: index + 1)
                                        }.disabled(index + 1 == library.pages.count)
                                    } label: {
                                        Image(systemName: "ellipsis").frame(width: 30, height: 32)
                                    }
                                    .accessibilityIdentifier("page.options.\(index+1)")
                                }.font(.caption).foregroundStyle(active ? Style.accent : .secondary)
                            }.id(item.id)
                        }
                    }.padding(.horizontal, 14).padding(.vertical, 6)
                }
                .onChange(of: library.page?.id, initial: true) { _, id in
                    if let id { reader.scrollTo(id, anchor: .center) }
                }
            }
        }.background(Style.sidebar).frame(width: 148)
    }
}

private struct PageThumbnail: View {
    let library: Library
    let item: Page
    let revision: Int
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Canvas { ctx, size in
                ctx.withCGContext { cg in
                    cg.scaleBy(x: size.width / Paper.bounds.width, y: size.height / Paper.bounds.height)
                    item.style.draw(in: cg)
                }
            }
            if let image { Image(uiImage: image).resizable() }
        }
        .aspectRatio(7.0 / 9.0, contentMode: .fit)
        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
        .task(id: revision) {
            do {
                if image != nil { try await Task.sleep(for: .milliseconds(500)) }
                guard let book = library.currentID else { return }
                let stored = try await library.store.drawing(for: item.id)
                try Task.checkCancellation()
                let original = item.pdfIndex == nil ? nil : try await library.sourceBytes(for: item, in: book)
                try Task.checkCancellation()
                let rendered = try await Self.render(stored.data, original, item.pdfIndex)
                try Task.checkCancellation()
                image = rendered
            } catch { if !Task.isCancelled { image = nil } }
        }
    }

    @concurrent private static func render(_ ink: Data?, _ original: Data?, _ index: Int?) async throws -> UIImage
    {
        let drawing = try ink.map { try PKDrawing(data: $0) }
        let textbook = try original.flatMap { bytes in try index.map { try Textbook(bytes, index: $0) } }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 224, height: 288), format: format).image { ctx in
            ctx.cgContext.scaleBy(x: 0.16, y: 0.16)
            textbook?.draw(in: ctx.cgContext)
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                drawing?.image(from: Paper.bounds, scale: 0.16).draw(in: Paper.bounds)
            }
        }
    }
}
