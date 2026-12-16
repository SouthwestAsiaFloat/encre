import EncreCore
import SwiftUI

struct StudyHub: View {
    private enum Section: String, CaseIterable {
        case suggestions = "候选题"
        case review = "复习"
        case history = "记录"
    }

    @Bindable var model: StudyModel
    let library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var section = Section.suggestions
    @State private var editing: StudyQuestion?
    @State private var selectedTab = false
    let explicitStudy: Bool
    @AppStorage(EncreApp.preference("automaticStudy")) private var automatic = true
    @State private var choosingModel = false
    @State private var confirmScope = false
    @State private var resumeAfterSettings = false
    @State private var generationTask: Task<Void, Never>?
    @Environment(\.scenePhase) private var phase

    private var hasAutomaticCards: Bool {
        model.overview?.cards.contains {
            $0.batch != nil && !$0.archived && $0.item.source.notebookID == library.currentID
        } == true
    }

    var body: some View {
        if #available(iOS 18, *) {
            content.presentationSizing(.page)
        } else {
            content
        }
    }

    private var content: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let overview = model.overview, overview.hasStudy || !overview.recentReviews.isEmpty {
                    Picker("学习内容", selection: Binding(get: { section }, set: {
                        selectedTab = true
                        section = $0
                    })) {
                        ForEach(Section.allCases, id: \.self) { part in
                            Text(part.rawValue).tag(part)
                        }
                    }
                    .pickerStyle(.segmented).padding(.horizontal, 20).padding(.bottom, 12)
                }
                if let problem = model.problem {
                    HStack {
                        Text(problem).font(.footnote)
                        Spacer()
                        Button("重试") { model.wake() }
                    }
                    .padding().background(.orange.opacity(0.1))
                }
                ScrollView {
                    if let overview = model.overview {
                        VStack(spacing: 16) {
                            if section != .history {
                                conflicts(overview.conflicts.filter { $0.source.notebookID == library.currentID })
                            }
                            if section != .history, let id = library.currentID, library.canUseModel {
                                paperPanel(id)
                            }
                            switch section {
                            case .suggestions:
                                if overview.hasStudy {
                                    candidates(overview)
                                } else {
                                    introduction
                                }
                            case .review:
                                ReviewSession(model: model, overview: overview, notebookID: library.currentID,
                                              access: library.access, locate: locate)
                            case .history:
                                ReviewHistory(entries: overview.recentReviews)
                            }
                        }
                        .padding(20)
                        .frame(maxWidth: 660)
                        .frame(maxWidth: .infinity)
                        .id(section)
                    } else if model.problem == nil {
                        ProgressView().padding(32)
                    }
                }
                .background(Style.sidebar)
                .allowsHitTesting(!model.busy)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        Text("学习").font(.headline)
                        Button { choosingModel = true } label: {
                            HStack(spacing: 5) {
                                Text(library.access.provider?.name ?? "仅在本机")
                                Image(systemName: "chevron.down").font(.caption2)
                            }
                            .font(.caption.weight(.medium)).foregroundStyle(Style.accent)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(Style.tint, in: .capsule)
                        }
                        .accessibilityIdentifier("lesson.settings")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("study.close")
                }
            }
            .task {
                await model.refresh()
                guard !Task.isCancelled else { return }
                preparePaper(generate: automatic || explicitStudy)
            }
            .onDisappear { generationTask?.cancel() }
            .onChange(of: phase) { _, phase in
                if phase == .background { generationTask?.cancel() }
            }
            .onChange(of: hasAutomaticCards, initial: true) { _, ready in
                if ready && !selectedTab && editing == nil { section = .review }
            }
            .sheet(isPresented: $choosingModel, onDismiss: {
                confirmScope = false
                if resumeAfterSettings {
                    resumeAfterSettings = false
                    preparePaper()
                }
            }) {
                SettingsScreen(library: library, entry: confirmScope ? .consent : .model) {
                    resumeAfterSettings = true
                }
            }
            .sheet(item: $editing) { item in
                QuestionEditor(item: item, library: library)
            }
            .alert(
                "操作未完成",
                isPresented: Binding(
                    get: { model.issue != nil },
                    set: { if !$0 { model.issue = nil } })
            ) {
                Button("好") { model.issue = nil }
            } message: {
                Text(model.issue ?? "")
            }
        }
        .tint(Style.accent)
    }

    private func preparePaper(generate: Bool = true) {
        guard let id = library.currentID, library.canUseModel else { return }
        generationTask?.cancel()
        guard generate, library.connection != nil else {
            model.preparePaper(id, access: library.access, generate: generate)
            return
        }
        guard let permission = library.permission else {
            model.preparePaper(id, access: library.access, generate: false)
            confirmScope = true
            choosingModel = true
            return
        }
        if library.page?.background != nil && permission != .annotatedPages {
            model.preparePaper(id, access: library.access, generate: false)
            return
        }
        if permission == .local {
            model.preparePaper(id, access: library.access)
            return
        }
        generationTask = Task {
            do {
                guard phase == .active else { return }
                if library.access.provider == nil { try await library.activateLessons() }
                guard !Task.isCancelled, phase == .active, library.currentID == id else { return }
                model.preparePaper(id, access: library.access, focus: library.page?.id)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled, phase == .active {
                    model.issue = "暂时无法开启云端出题，请检查密钥或笔记保存状态。已有复习题仍可使用。"
                }
            }
        }
    }

    @ViewBuilder private func paperPanel(_ id: Int64) -> some View {
        if library.page?.background != nil, library.connection?.service == .deepseek,
           library.permission != .annotatedPages, !model.composing {
            Button("授权用原页和笔迹出题") {
                confirmScope = true
                choosingModel = true
            }.accessibilityIdentifier("lesson.annotated").studyPanel()
        }
        if model.composing {
            HStack {
                ProgressView()
                Text(model.report?.waiting ?? 0 > 0 ? "等待笔迹识别" : "核对知识点与本轮练习")
                Spacer()
                Button("取消") {
                    model.cancelPaper()
                    model.preparePaper(id, access: library.access, generate: false)
                }.accessibilityIdentifier("paper.cancel")
            }.studyPanel()
        } else if let info = model.report {
            let goals = info.goals.filter { $0.paper == info.latest }
            let active = Set((model.overview?.cards ?? []).filter { !$0.archived }.map(\.id))
            let covered = goals.filter { $0.question.map(active.contains) == true }
            let count = Set(covered.compactMap(\.question)).count
            if !goals.isEmpty || info.pending > 0 || info.uncertain > 0 || model.paperMessage != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if !goals.isEmpty {
                        DisclosureGroup("本轮 \(count) 题 · 已核验练习 \(covered.count)/\(goals.count) 个目标") {
                            ForEach(goals) { goal in
                                VStack(alignment: .leading, spacing: 5) {
                                    let included = goal.question.map(active.contains) == true
                                    Label(goal.goal, systemImage: included ? "checkmark.circle" : "circle.dashed")
                                    if goal.demand != nil {
                                        Text(goal.expectation).font(.subheadline)
                                    }
                                    if !included, goal.question != nil { Text("已归档").font(.caption) }
                                    Text((goal.kind == "infer" ? "归纳 · " : "") + goal.claim)
                                        .foregroundStyle(.secondary)
                                    ForEach(Array(goal.sources.enumerated()), id: \.offset) { _, link in
                                        Button("第 \(link.source.pageNumber) 页 · " + link.text) { locate(link.source) }
                                            .lineLimit(2)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                            }
                        }.accessibilityIdentifier("paper.goals")
                    }
                    if info.pending > 0 || info.uncertain > 0 {
                        Text("本书待补 \(info.pending) 段 · 证据不足或仅本地保留 \(info.uncertain) 段")
                            .foregroundStyle(.secondary)
                    }
                    if let message = model.paperMessage { Text(message).foregroundStyle(.secondary) }
                    ForEach(info.followUps, id: \.reason) { item in
                        Text("\(item.reason) · \(item.count) 段").foregroundStyle(.secondary)
                    }
                    if info.pending > 0 || info.uncertain > 0 || model.paperMessage != nil {
                        if library.connection != nil || DeviceProposal.available {
                            Button("继续组卷") { preparePaper() }.accessibilityIdentifier("paper.resume")
                        } else {
                            Button("设置大模型") { choosingModel = true }
                        }
                    }
                }.font(.subheadline).studyPanel()
            }
        }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(
                uiImage: SampleDrawing.drawing.image(
                    from: CGRect(x: 90, y: 50, width: 1220, height: 860), scale: 1)
            )
            .resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 224).padding(14)
            .background(.white, in: .rect(cornerRadius: 18))
            .accessibilityLabel("手写示例，été 夏天，hiver 冬天")
            Text("从两行笔记开始").font(.title2.bold()).foregroundStyle(Style.ink)
            Text("新建一本可以擦改的手写示例。对照原文确认题目，采纳后就能开始复习。")
                .font(.body)
            Button(action: create) {
                Label("创建示例笔记本", systemImage: "book.closed.fill")
                    .frame(maxWidth: .infinity, minHeight: 36).font(.headline)
            }
            .buttonStyle(.borderedProminent).accessibilityIdentifier("study.create")
            Text("普通页按习惯写笔记。停笔后，能核对原文的新题会自动加入复习。教材圈注和其他候选可在这里核对。示例使用两道固定题。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func conflicts(_ sources: [PausedSource]) -> some View {
        if !sources.isEmpty {
            DisclosureGroup {
                Text("这本笔记中，同一提示有不同答案。这些题暂不复习。原文订正或补充语境后会自动重新核对。")
                    .font(.subheadline).foregroundStyle(.secondary)
                ForEach(sources) { item in
                    Button {
                        locate(item.source)
                    } label: {
                        HStack {
                            Text(item.cue + " · " + item.answer).multilineTextAlignment(.leading)
                            Spacer()
                            Text("第 \(item.source.pageNumber) 页").fixedSize()
                            Image(systemName: "text.viewfinder")
                        }
                        .font(.subheadline).padding(.vertical, 8)
                    }
                }
            } label: {
                Label("答案有分歧 · 查看 \(sources.count) 处原文", systemImage: "doc.on.doc")
                    .font(.subheadline.weight(.medium))
            }
            .studyPanel()
            .accessibilityIdentifier("review.conflicts")
        }
    }

    @ViewBuilder
    private func candidates(_ overview: StudyOverview) -> some View {
        let currentOnly = hasAutomaticCards
        let activeCards = overview.cards.filter {
            !$0.archived && (!currentOnly || $0.item.source.notebookID == library.currentID)
        }
        if !activeCards.isEmpty {
            Button {
                section = .review
            } label: {
                HStack {
                    Image(systemName: "rectangle.stack.fill")
                    Text("复习卡片 · \(activeCards.count) 张").font(.subheadline)
                    Spacer()
                    Text("前往复习").font(.subheadline.bold())
                    Image(systemName: "chevron.right").font(.caption)
                }
                .padding().background(Style.tint, in: .rect(cornerRadius: 14))
            }
            .accessibilityIdentifier("study.startReview")
        }
        if overview.suggestions.isEmpty {
            let pending = overview.analyses.contains { $0.state.isProcessing }
            let failed = overview.analyses.contains { $0.state == .failed }
            VStack(spacing: 12) {
                if pending {
                    ProgressView()
                } else if failed {
                    Image(systemName: "exclamationmark.circle").font(.title).foregroundStyle(.orange)
                } else {
                    Image(systemName: "checkmark.circle").font(.title).foregroundStyle(Style.accent)
                }
                if pending {
                    Text("正在处理已保存的笔迹").font(.headline)
                } else if failed {
                    Text("处理未完成，可在下方重试").font(.headline)
                } else {
                    Text("当前没有待确认的题目").font(.headline)
                    Text("继续记录词义、例句或课堂要点，新题会按笔记批次出现在复习里。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 18)
        }
        ForEach(overview.suggestions) { item in
            VStack(alignment: .leading, spacing: 14) {
                if item.evidence != nil {
                    HStack {
                        Text(item.method.label).font(.caption.bold()).foregroundStyle(Style.accent)
                            .padding(.horizontal, 9).padding(.vertical, 5).background(
                                Style.tint, in: .capsule)
                        Spacer()
                        Button("编辑", systemImage: "pencil") { editing = item }
                            .font(.subheadline).accessibilityIdentifier("edit.\(item.id)")
                    }
                }
                Text(item.question.isEmpty ? "请对照笔迹填写题目" : item.question).font(.title3.weight(.semibold))
                    .foregroundStyle(Style.ink)
                if !item.answer.isEmpty {
                    HStack(alignment: .firstTextBaseline) {
                        Text("答案").font(.subheadline).foregroundStyle(.secondary)
                        Text(item.answer).font(.body.weight(.medium))
                    }
                }
                SourceButton(item: item, locate: locate)
                HStack {
                    Button("忽略") { model.decide(item, as: .dismissed) }
                        .foregroundStyle(.secondary).accessibilityIdentifier("dismiss.\(item.id)")
                    Spacer()
                    Button {
                        model.decide(item, as: .accepted)
                    } label: {
                        Label("采纳", systemImage: "plus").padding(.horizontal, 8)
                    }
                    .disabled(item.method == .manual || item.reference?.source.isCurrent == false)
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("accept.\(item.id)")
                }
            }
            .studyPanel()
        }
        if !overview.dismissed.isEmpty {
            DisclosureGroup("已忽略 · \(overview.dismissed.count)") {
                ForEach(overview.dismissed) { item in
                    HStack {
                        Text(item.question).font(.subheadline)
                        Spacer()
                        Button("恢复") { model.decide(item, as: .proposed) }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("restore.\(item.id)")
                    }.padding(.top, 10)
                }
            }
            .studyPanel()
        }
        VStack(alignment: .leading, spacing: 12) {
            Text("处理进度").font(.subheadline.weight(.semibold))
            ForEach(overview.analyses) { task in
                HStack {
                    Button {
                        dismiss()
                        library.open(task.notebookID, pageID: task.pageID)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(task.title).font(.subheadline.weight(.medium))
                            Text("第 \(task.revision) 版 · " + description(task))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("study.page.\(task.pageID)")
                    Spacer()
                    if task.state == .failed || (task.state == .completed && task.message != nil) {
                        Button("重试") { model.retry(task.pageID) }.buttonStyle(.bordered)
                    } else if task.state != .completed {
                        ProgressView()
                    } else {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Style.accent)
                    }
                }
                if let message = task.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            Divider()
            Text("手写识别和出题都可能有误，请对照原文。")
                .font(.footnote).foregroundStyle(.secondary)
            if let service = library.access.provider {
                Text("当前笔记本 · " + service.name + " · 剩余 \(library.access.remaining) 次")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("model.status")
            } else {
                Text(DeviceProposal.lesson.isAvailable
                    ? "本机模型可用 · 从新增笔记提取考点并核对原文"
                    : "本机模型不可用 · 暂用本地规则识别明确的词义和填空")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("model.status")
            }
            Button(overview.hasSamples ? "另建一份示例" : "创建示例笔记本", action: create)
                .font(.subheadline).accessibilityIdentifier("study.another")
        }
        .studyPanel()
    }

    private func description(_ task: PageAnalysis) -> String {
        switch task.state {
        case .pending: task.attempts > 0 ? "等待重试" : "等待处理"
        case .running: "处理中"
        case .completed: "已处理 · \(task.matchCount) 项"
        case .failed: "已暂停，已尝试 \(task.attempts) 次"
        }
    }

    private func locate(_ source: SourceLocation) {
        dismiss()
        library.locate(source)
    }

    private func create() {
        dismiss()
        library.createSample()
    }
}

struct SourceButton: View {
    let item: StudyQuestion
    let locate: (SourceLocation) -> Void

    var body: some View {
        Button {
            locate(item.source)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "text.viewfinder").font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    if let evidence = item.evidence {
                        Text(evidence.origin.label + " · 第 \(item.source.revision) 版")
                            .font(.caption.weight(.semibold))
                        if !evidence.context.isEmpty {
                            Text(evidence.context).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Text(item.excerpt.isEmpty ? "查看手写区域" : item.excerpt).font(.subheadline.weight(.medium))
                    if let evidence = item.evidence, evidence.focus.text != item.excerpt {
                        Text("已标记 · " + evidence.focus.text).font(.caption)
                    }
                    Text("\(item.source.notebookTitle) · 第 \(item.source.pageNumber) 页")
                        .lineLimit(1).font(.caption).foregroundStyle(Style.ink.opacity(0.74))
                }
                Spacer(minLength: 2)
                Text(item.source.isCurrent ? "查看原文" : "查看现页").font(.caption.weight(.medium))
                Image(systemName: "chevron.right").font(.caption2)
            }
            .padding(12).background(Style.tint.opacity(0.7), in: .rect(cornerRadius: 12))
        }
        .accessibilityIdentifier("source.\(item.id)")
        if let note = item.evidence?.note {
            Button {
                locate(item.source.locating(note.region))
            } label: {
                Label("相关笔迹 · " + (note.text.isEmpty ? "未识别，点此查看笔迹" : note.text), systemImage: "pencil.line")
                    .font(.subheadline)
            }.accessibilityIdentifier("note.\(item.id)")
        }
        ForEach(Array(item.citations.enumerated()), id: \.offset) { index, citation in
            Button { locate(citation.source) } label: {
                Label("共同依据 · 第 \(citation.source.pageNumber) 页 · " + citation.text, systemImage: "text.viewfinder")
                    .font(.subheadline)
            }.accessibilityIdentifier("paper.source.\(index)")
        }
        if let link = item.reference {
            Button {
                locate(link.source)
            } label: {
                Label(
                    "手动引用 · \(link.source.notebookTitle) · 第 \(link.source.pageNumber) 页 · \(link.text)",
                    systemImage: "link"
                ).font(.subheadline)
            }.disabled(link.source.currentRevision < 0)
            if !link.source.isCurrent {
                Text("引用已变更或归档，请重新核对。").foregroundStyle(.orange).font(.footnote)
            }
        }
    }
}

extension View {
    func studyPanel() -> some View {
        padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(.white, in: .rect(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.05)) }
    }
}

struct StudyRibbon: View {
    let page: CanvasPage
    let model: StudyModel
    let open: () -> Void

    private var analysis: PageAnalysis? {
        model.overview?.analyses.first(where: { $0.pageID == page.id })
    }

    private var caption: String {
        if page.highlight != nil { return "已标出题目来源" }
        if page.status == .saving { return "正在保存笔迹" }
        if case .failed = page.status { return "笔迹尚未保存" }
        if model.problem != nil { return "本机处理暂停" }
        guard let analysis else { return "等待处理" }
        switch analysis.state {
        case .pending: return "等待停笔"
        case .running: return "比对中"
        case .failed: return "处理失败，可重试"
        case .completed:
            let count = model.overview?.suggestions.filter { $0.source.pageID == page.id }.count ?? 0
            if count > 0 { return "\(count) 道候选题" }
            return "已匹配 \(analysis.matchCount) 行"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: page.highlight == nil ? "book.closed" : "text.viewfinder")
            Text("本地示例").bold()
            Text("·")
            Text(caption).lineLimit(1).accessibilityIdentifier("study.status")
                .accessibilityValue(analysis.map { "第 \($0.revision) 版" } ?? "")
            Spacer()
            if page.highlight != nil {
                Button("取消定位") { page.highlight = nil }.accessibilityIdentifier("study.clearSource")
            } else {
                Button("查看学习", action: open).accessibilityIdentifier("study.openSample")
            }
        }
        .font(.subheadline).foregroundStyle(Style.accent)
        .padding(.horizontal, 18).frame(minHeight: 40).background(Style.tint)
    }
}

extension Evidence.Origin {
    fileprivate var label: String {
        switch self {
        case .handwriting: "我的手写 · 本机识别"
        case .pdf: "教材原文 · 文字层"
        case .ocr: "教材原文 · 扫描识别"
        }
    }
}

extension GenerationMethod {
    var origin: String {
        switch self {
        case .device: "本机模型"
        case .deepSeek: "DeepSeek"
        case .qwen: "通义千问"
        case .gemini: "Gemini 3.1 Flash-Lite"
        case .hydrogen: "Gemini 4 Hydrogen"
        default: "本地规则"
        }
    }

    fileprivate var label: String {
        switch self {
        case .device: "端侧模型推断 · 请核对"
        case .qwen, .deepSeek, .gemini, .hydrogen: origin
        case .cloze: "原文挖空 · 本地规则"
        case .pairing: "旁注配对 · 本地规则"
        case .manual: "需要手动补题"
        case .edited: "我已编辑"
        case .sample: "固定示例"
        }
    }
}

private struct QuestionEditor: View {
    let item: StudyQuestion
    let library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var question: String
    @State private var answer: String
    @State private var focus: Fragment?
    @State private var link: HandwritingMatch?
    @State private var query = ""
    @State private var matches = [HandwritingMatch]()

    init(item: StudyQuestion, library: Library) {
        self.item = item
        self.library = library
        _question = State(initialValue: item.question)
        _answer = State(initialValue: item.answer)
        _link = State(initialValue: item.reference)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("复习题") {
                    TextField("题目", text: $question, axis: .vertical).accessibilityIdentifier(
                        "editor.question")
                    TextField("答案", text: $answer, axis: .vertical).accessibilityIdentifier("editor.answer")
                }
                if let evidence = item.evidence {
                    Section(evidence.origin.label) {
                        Text(item.excerpt.isEmpty ? "本机未能读出手写内容" : item.excerpt)
                        if evidence.line.count > 1 {
                            Menu {
                                Button("原标记") { focus = nil }
                                ForEach(Array(evidence.line.enumerated()), id: \.offset) { _, token in
                                    Button(token.text) { focus = token }
                                }
                            } label: {
                                Label("定位到 · " + (focus ?? evidence.focus).text, systemImage: "scope")
                            }
                            Text("选择同一行的词可纠正定位。请同时核对并修改上方问答。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if let note = evidence.note {
                            Text("我的旁注 · " + (note.text.isEmpty ? "未识别" : note.text))
                        }
                    }
                }
                if library.handwritingRule != nil || link != nil {
                    Section("手动引用其他页的笔记") {
                        if let link {
                            Text(
                                "\(link.source.notebookTitle) · 第 \(link.source.pageNumber) 页 · \(link.text)")
                            Button("移除引用", role: .destructive) { self.link = nil }
                        } else {
                            TextField("搜索其他页的手写正文", text: $query)
                                .autocorrectionDisabled().textInputAutocapitalization(.never)
                            ForEach(matches) { match in
                                Button(
                                    "\(match.source.notebookTitle) · 第 \(match.source.pageNumber) 页 · \(match.text)"
                                ) {
                                    link = match
                                }
                            }
                        }
                    }
                }
            }
            .task { library.prepareSearch() }
            .task(id: "\(query)/\(library.searchRevision)") {
                let results = try? await library.search(query)
                if !Task.isCancelled {
                    matches = Array(
                        (results?.matches ?? []).filter { $0.source.pageID != item.source.pageID }.prefix(12))
                }
            }
            .navigationTitle("编辑候选题")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task {
                            if await library.study.edit(
                                item, question: question, answer: answer, focus: focus, link: link)
                                || library.study.issue != nil
                            {
                                dismiss()
                            }
                        }
                    }
                    .accessibilityIdentifier("editor.save")
                    .disabled(
                        question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || link?.source.isCurrent == false || library.study.busy)
                }
            }
        }
    }
}
