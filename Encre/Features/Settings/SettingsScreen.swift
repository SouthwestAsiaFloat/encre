import EncreCore
import SwiftUI

/// Shared by the notebook menu, Study and the chapter preview.
struct SettingsScreen: View {
    enum Entry { case general, model, consent, chapters }
    private enum Destination: Hashable { case model, privacy, consent }
    let library: Library
    let entry: Entry
    var ink: Binding<Ink>?
    var onStudy: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @AppStorage(EncreApp.preference("pencilOnly")) private var pencilOnly = UIPencilInteraction
        .prefersPencilOnlyDrawing
    @AppStorage(EncreApp.preference("newBookPaper")) private var paper = Paper.dots
    @AppStorage(EncreApp.preference("automaticStudy")) private var automatic = true
    @State private var path: [Destination] = []
    @State private var selected: CloudLesson = .qwen
    @State private var key = ""
    @State private var editing = false
    @State private var working = false
    @State private var connectionTask: Task<Void, Never>?
    @State private var message: String?
    @State private var confirmRemoval = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                switch entry {
                case .general: general
                case .model, .chapters: model
                case .consent: consent
                }
            }
            .navigationDestination(for: Destination.self) { destination in
                Group {
                    switch destination {
                    case .model: model
                    case .privacy: privacy
                    case .consent: consent
                    }
                }.toolbar { done }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { done }
        }
        .settingsSize()
        .presentationCornerRadius(26)
        .interactiveDismissDisabled(working)
        .tint(Style.accent)
        .onAppear {
            selected = entry == .chapters ? .deepseek : library.connection?.service ?? .qwen
        }
        .onChange(of: phase) { _, phase in
            if phase == .background {
                connectionTask?.cancel()
                key = ""
            }
        }
        .onDisappear {
            connectionTask?.cancel()
            key = ""
        }
        .alert("操作未完成", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    @ToolbarContentBuilder private var done: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("完成") { dismiss() }.disabled(working).accessibilityIdentifier("lesson.done")
        }
    }

    private var general: some View {
        Form {
            Section("书写") {
                Toggle(isOn: $pencilOnly) { label("仅用 Apple Pencil 书写", "pencil") }
                    .accessibilityIdentifier("settings.pencil")
                if let ink {
                    Toggle(isOn: ink.autoReturn) { label("擦完自动切回原笔", "eraser") }
                        .accessibilityIdentifier("settings.eraser")
                }
                Picker(selection: $paper) {
                    ForEach(Paper.allCases, id: \.self) { Text($0.name).tag($0) }
                } label: {
                    label("新笔记本默认纸张", paper.symbol)
                }
                .accessibilityIdentifier("settings.paper")
            }.listRowBackground(Color.white)
            Section {
                NavigationLink(value: Destination.model) {
                    HStack {
                        label("大模型", "sparkles")
                        Spacer()
                        Text(library.connection?.service.name ?? "仅在本机").foregroundStyle(Style.accent)
                    }
                }.accessibilityIdentifier("settings.model")
                Toggle(isOn: $automatic) { label("打开学习时自动出题", "book") }
                    .accessibilityIdentifier("settings.automatic")
            } header: {
                Text("智能学习")
            } footer: {
                Text("关闭后仍会在本机识别笔迹，可在「学习」中手动组卷。")
            }.listRowBackground(Color.white)
            HStack {
                Style.wordmark
                Spacer()
                Text(
                    "版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") · \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")"
                )
                .font(.footnote).foregroundStyle(.secondary)
            }.listRowBackground(Color.clear)
        }
        .settingsSurface("设置")
    }

    private var saved: ModelConnection? {
        guard let connection = library.connection, connection.service == selected, !editing else { return nil }
        return connection
    }

    private var model: some View {
        ScrollView {
            VStack(spacing: 17) {
                ModelMark(connected: saved != nil)
                VStack(spacing: 0) {
                    HStack {
                        label("模型服务", "cloud")
                        Spacer()
                        if entry == .chapters {
                            Text(CloudLesson.deepseek.name)
                        } else {
                            Menu {
                                ForEach(CloudLesson.selectable, id: \.self) { service in
                                    Button {
                                        if selected != service {
                                            key = ""
                                            editing = false
                                            selected = service
                                        }
                                    } label: {
                                        if selected == service {
                                            Label(service.name, systemImage: "checkmark")
                                        } else {
                                            Text(service.name)
                                        }
                                    }
                                }
                            } label: {
                                HStack {
                                    Text(selected.name)
                                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                                }.frame(minHeight: 44)
                            }.accessibilityIdentifier("lesson.service")
                        }
                    }.frame(minHeight: 55)
                    Divider().padding(.leading, 34)
                    HStack(spacing: 10) {
                        label("API Key", "key").fixedSize()
                        if let saved {
                            Spacer()
                            Text("•••• \(saved.suffix)").foregroundStyle(.secondary).monospaced()
                            Button("更换") { editing = true }.accessibilityIdentifier("lesson.replace")
                        } else {
                            SecureField("粘贴 API Key", text: $key)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .keyboardType(.asciiCapable).multilineTextAlignment(.trailing)
                                .submitLabel(.done).accessibilityIdentifier("lesson.key")
                        }
                    }.frame(minHeight: 55)
                }
                .padding(.horizontal, 17)
                .background(.white, in: .rect(cornerRadius: 16))
                .foregroundStyle(Style.ink)
                if let problem = library.keychainIssue {
                    Text(problem).font(.footnote).foregroundStyle(.red)
                    Button("重新读取钥匙串") { Task { await library.restoreConnection() } }
                } else if saved != nil {
                    Label("已连接 · \(selected.recipient)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Style.accent).font(.subheadline)
                        .accessibilityIdentifier("lesson.connected")
                    if entry == .chapters {
                        mainButton("返回分章预览", id: "lesson.preview") { dismiss() }
                    } else if library.canUseModel {
                        mainButton("用这本笔记出题", id: "lesson.try") {
                            if library.permission == nil || library.permission == .local ||
                               (library.page?.background != nil && library.permission != .annotatedPages) {
                                path.append(.consent)
                            } else {
                                start()
                            }
                        }
                    } else {
                        Text("打开非示例笔记即可使用云端出题。").font(.footnote).foregroundStyle(.secondary)
                    }
                    if entry != .chapters {
                        Button {
                            path.append(.privacy)
                        } label: {
                            Label("隐私与数据使用", systemImage: "hand.raised")
                        }.accessibilityIdentifier("lesson.privacy")
                        Button("断开连接", role: .destructive) { confirmRemoval = true }
                            .accessibilityIdentifier("lesson.disconnect")
                    }
                } else {
                    Label("仅向\(selected.recipient)验证密钥，不发送笔记。验证通过后存入本机钥匙串。", systemImage: "lock")
                        .font(.footnote).foregroundStyle(.secondary).frame(
                            maxWidth: .infinity, alignment: .leading)
                    if library.connection != nil {
                        Text("保存后会替换原连接，每本笔记需要重新授权。").font(.footnote).foregroundStyle(.secondary)
                    }
                    mainButton(working ? "正在验证…" : "保存并连接", id: "lesson.enable") {
                        let token = key
                        run {
                            try await library.connect(selected, token: token)
                            key = ""
                            editing = false
                        }
                    }.disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || phase != .active)
                    if library.connection != nil {
                        Button("取消更换") {
                            if entry == .chapters {
                                dismiss()
                            } else {
                                selected = library.connection?.service ?? .qwen
                                editing = false
                                key = ""
                            }
                        }
                    } else {
                        Button("隐私与数据使用") { path.append(.privacy) }.accessibilityIdentifier("lesson.privacy")
                    }
                }
            }.frame(maxWidth: 460).padding(24).frame(maxWidth: .infinity)
        }
        .disabled(working)
        .background(Style.sidebar)
        .navigationTitle("大模型").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(working)
        .confirmationDialog("移除本机密钥并停止所有笔记本的云端出题？", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("移除密钥", role: .destructive) { run { try await library.disconnect() } }
        }
    }

    private var privacy: some View {
        Form {
            Section("密钥与笔记") {
                Text("保存密钥不会上传笔记。每本笔记单独授权。更换服务或密钥会使原授权失效。云端服务可能按用量收费。")
                Text("打开学习或手动出题时，按本册授权处理待补内容。每次最多 20 次请求、6 张图。只有主动请求点评才会发送你的作答。")
            }
            if let connection = library.connection, connection.service == .deepseek {
                Section {
                    let enabled = library.documents.authorization == connection.id
                    Toggle("允许后台理解新导入的 PDF", isOn: Binding(get: { enabled }, set: { allowed in
                        run { try await library.documents.decide(allowed ? connection.id : nil, pictures: false, store: library.store) }
                    })).accessibilityIdentifier("privacy.pdf")
                    if enabled {
                        Toggle("扫描教材允许整页图片", isOn: Binding(get: { library.documents.allowsPictures }, set: { allowed in
                            run { try await library.documents.decide(connection.id, pictures: allowed, store: library.store) }
                        })).accessibilityIdentifier("privacy.pdfImages")
                    }
                } header: {
                    Text("教材隐私")
                } footer: {
                    Text("仅对今后整本导入的 PDF 生效。DeepSeek 官方 API 会收到目录、标题、页码和必要的逐页摘录或本机识别文字，用于理解批注语境。若允许图片，18 页以内的教材可能发送缺少文字层的整页图片，纯扫描件可能包含所有页。每本最多 20 次请求，按量收费。不会上传 PDF 文件、插入页或笔迹。关闭后停止新的发送。")
                }
            }
            if let connection = library.connection, let book = library.book {
                Section {
                    LabeledContent("接收方", value: connection.service.recipient)
                    LabeledContent("本册权限", value: scopeName)
                    if library.canUseModel {
                        Button("更改本册权限") { path.append(.consent) }.accessibilityIdentifier("lesson.changeScope")
                    }
                    if let scope = library.permission, scope != .local {
                        Button("停止发送，切回本机", role: .destructive) {
                            run { try await library.decide(.local, book: book.id, connection: connection) }
                        }.accessibilityIdentifier("lesson.stop")
                    }
                } header: {
                    Text(book.title)
                } footer: {
                    Text("停止后不会发送新内容。已经发出的请求无法收回。")
                }
            }
        }.disabled(working).settingsSurface("隐私与数据使用")
    }

    private var scopeName: String {
        switch library.permission {
        case .local: "仅在本机"
        case .text: "仅文字"
        case .crops: "文字与局部笔迹"
        case .fullPage: "文字、局部和整页笔迹"
        case .annotatedPages: "整页笔迹、PDF 和照片背景"
        case nil: "未授权"
        }
    }

    @ViewBuilder private var consent: some View {
        if let book = library.book, let connection = library.connection {
            ConsentForm(
                book: book, connection: connection, scope: library.permission,
                manage: path.contains(.privacy)
            ) { scope in
                let manage = path.contains(.privacy)
                run {
                    try await library.decide(scope, book: book.id, connection: connection)
                    if manage { path.removeLast() } else { start() }
                }
            }.disabled(working).navigationBarBackButtonHidden(working)
        }
    }

    private func start() {
        onStudy()
        dismiss()
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        connectionTask = Task {
            defer {
                working = false
                connectionTask = nil
            }
            do { try await action() } catch is CancellationError {} catch is URLError {
                if !Task.isCancelled { message = "无法连接，请检查网络后重试。" }
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func label(_ title: String, _ symbol: String) -> some View {
        Label {
            Text(title).foregroundStyle(Style.ink)
        } icon: {
            Image(systemName: symbol).foregroundStyle(Style.accent)
        }
    }
}

private struct ConsentForm: View {
    let book: Notebook
    let connection: ModelConnection
    let scope: LessonPermission?
    let manage: Bool
    let save: (LessonPermission) -> Void
    @State private var images = false
    @State private var fullPage = false
    @State private var documents = false

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Image(systemName: "checkmark.shield").font(.system(size: 31)).foregroundStyle(Style.accent)
                    .frame(width: 58, height: 58).background(Style.tint, in: .rect(cornerRadius: 18))
                Text("允许用这本笔记出题吗？").font(.title3.bold())
                Text(
                    "「\(book.title)」进入学习后会自动整理新增和改写的章节，并出题。待处理的手写识别文字、相邻页摘录、行位置、旁注、相对页序、章节语境和生成的题目将发送至\(connection.service.recipient)，可能包含旧笔记和手动章名。服务商可能按用量收费。"
                )
                .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 0) {
                    Toggle("同时发送局部笔迹图", isOn: $images).accessibilityIdentifier("lesson.images").frame(
                        minHeight: 52)
                    if images {
                        Divider()
                        Toggle("允许发送整页笔迹", isOn: $fullPage).accessibilityIdentifier("lesson.overview").frame(
                            minHeight: 52)
                        if fullPage && connection.service == .deepseek {
                            Divider()
                            Toggle("同时发送 PDF 和照片背景", isOn: $documents)
                                .accessibilityIdentifier("lesson.documents").frame(minHeight: 52)
                        }
                    }
                }.padding(.horizontal, 16).background(.white, in: .rect(cornerRadius: 15))
                Text(
                    (images ? "包括页面布局和邻近笔迹。\(fullPage ? "整页可能包含无关的私密内容。" : "不发整页图片。")" : "不发送图片。")
                        + (documents && fullPage && images
                            ? "DeepSeek 将收到本册批注页的完整背景与笔迹合成图、增量位置、相邻页文字和识别结果，包括插入的 PDF 页和照片。"
                            : "学习时不发送 PDF 和照片背景。")
                        + "不发送原始文件。每次学习最多 20 次请求、6 张图。授权适用于今后本册分章和出题，可在「隐私与数据使用」中撤回。"
                )
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                mainButton(manage ? "保存本册权限" : "允许本册并出题", id: "lesson.allow") {
                    save(images ? (fullPage ? (documents ? .annotatedPages : .fullPage) : .crops) : .text)
                }
                Button("仅在本机出题") { save(.local) }.accessibilityIdentifier("lesson.local")
            }.foregroundStyle(Style.ink).frame(maxWidth: 460).padding(22).frame(maxWidth: .infinity)
        }
        .background(Style.sidebar)
        .navigationTitle("本册授权").navigationBarTitleDisplayMode(.inline)
        .onAppear {
            documents = scope == .annotatedPages && connection.service == .deepseek
            fullPage = scope == .fullPage || documents
            images = scope == .crops || fullPage
        }
        .onChange(of: images) { _, allowed in if !allowed { fullPage = false } }
        .onChange(of: fullPage) { _, allowed in if !allowed { documents = false } }
    }
}

private func mainButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
    Button(title, action: action).buttonStyle(SettingsActionStyle()).accessibilityIdentifier(id)
}

private struct SettingsActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.semibold)
            .foregroundStyle(enabled ? Color.white : Style.ink.opacity(0.67))
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(enabled ? Style.accent : Style.tint, in: .rect(cornerRadius: 14))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

extension View {
    @ViewBuilder fileprivate func settingsSize() -> some View {
        if #available(iOS 18, *) { presentationSizing(.form) }
        else { self }
    }

    fileprivate func settingsSurface(_ title: String) -> some View {
        scrollContentBackground(.hidden).background(Style.sidebar).navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ModelMark: View {
    let connected: Bool
    var body: some View {
        ZStack {
            Capsule().fill(Style.tint).frame(width: 164, height: 50).rotationEffect(.degrees(-5))
            Path { p in
                p.move(to: CGPoint(x: 56, y: 49))
                p.addCurve(
                    to: CGPoint(x: 107, y: 43), control1: CGPoint(x: 84, y: 27), control2: CGPoint(x: 115, y: 33))
                p.addCurve(
                    to: CGPoint(x: 90, y: 47), control1: CGPoint(x: 95, y: 55), control2: CGPoint(x: 81, y: 48))
                p.addCurve(
                    to: CGPoint(x: 151, y: 44), control1: CGPoint(x: 110, y: 32), control2: CGPoint(x: 129, y: 59))
            }.stroke(Style.accent, lineWidth: 1.7)
            Image(systemName: "pencil.tip").rotationEffect(.degrees(-138)).offset(x: -45, y: -2)
            Image(systemName: connected ? "checkmark.icloud" : "icloud").offset(x: 66)
            Image(systemName: "sparkles").font(.caption).offset(x: 2, y: -17)
        }.frame(width: 220, height: 76).font(.system(size: 34, weight: .medium))
            .foregroundStyle(Style.accent).accessibilityHidden(true)
    }
}
