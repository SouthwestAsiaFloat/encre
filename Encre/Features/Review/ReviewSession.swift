import EncreCore
import SwiftUI

extension ReviewGrade {
    var title: String {
        switch self {
        case .again: "重来"
        case .hard: "困难"
        case .good: "记得"
        case .easy: "轻松"
        }
    }

    var delay: String {
        let seconds = Int(SampleSchedule.interval(for: self))
        return seconds < 86_400 ? "\(seconds / 60) 分钟" : "\(seconds / 86_400) 天"
    }
}

struct ReviewSession: View {
    let model: StudyModel
    let overview: StudyOverview
    let notebookID: Int64?
    let access: LessonAccess
    let locate: (SourceLocation) -> Void

    private enum Scope {
        case automatic, current, all, batch(Date)
    }
    @State private var scope = Scope.automatic

    private func selection(
        _ sets: [Date: [ReviewCard]], current: [ReviewCard]
    ) -> (label: String, cards: [ReviewCard]) {
        switch scope {
        case .batch(let date):
            if let set = sets[date] { return (batchLabel(date, set), set) }
        case .all: return ("全部卡片", overview.cards)
        case .automatic:
            if let date = current.filter({ !$0.archived && $0.item.paperID != nil }).compactMap(\.batch).max(),
               let set = sets[date], set.contains(where: { $0.isDue(at: .now) }) {
                return (batchLabel(date, set), set)
            }
        case .current: break
        }
        if current.contains(where: { $0.batch != nil && !$0.archived }) {
            return ("当前笔记本 · 按批次复习", current)
        }
        return ("全部卡片 · 按笔记批次复习", overview.cards)
    }

    private func batchLabel(_ date: Date, _ group: [ReviewCard]) -> String {
        guard let source = group.first?.item.source else { return "全部卡片" }
        if let id = group.first?.item.paperID {
            let pages = Set(group.flatMap { [$0.item.source.pageID] + $0.item.citations.map(\.source.pageID) })
            return "\(source.notebookTitle) · 题集 \(id) · \(pages.count) 页 · \(group.count) 张"
        }
        let time = date.formatted(date: .abbreviated, time: .standard)
        return "\(source.notebookTitle) · 第 \(source.pageNumber) 页 · \(time) · \(group.count) 张"
    }

    var body: some View {
        let sets = Dictionary(grouping: overview.cards.filter { $0.batch != nil }, by: { $0.batch! })
        let current = overview.cards.filter { $0.item.source.notebookID == notebookID }
        let latest = current.filter { !$0.archived }.compactMap(\.batch).max()
        let (label, scoped) = selection(sets, current: current)
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let cards = scoped.filter { !$0.archived }
            let due = cards.filter { $0.isDue(at: context.date) }
            let upcoming = cards.filter { !$0.needsConfirmation && $0.due > context.date }
            let changed = cards.filter(\.needsConfirmation)
            let archived = scoped.filter(\.archived)
            VStack(alignment: .leading, spacing: 16) {
                if !sets.isEmpty {
                    collectionPicker(sets, label: label, latest: latest)
                }
                if let current = due.first {
                    RecallCard(card: current, remaining: due.count, model: model, access: access, locate: locate)
                        .id("\(current.id)-\(current.reviewCount)-\(current.item.source.pageID)-\(current.item.source.revision)-\(current.item.editVersion)-\(current.item.question)")
                } else if cards.isEmpty {
                    Label("还没有可复习的卡片。", systemImage: "rectangle.stack")
                        .font(.subheadline).studyPanel()
                } else if !upcoming.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("暂时没有到期卡片", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Style.accent).font(.headline)
                        if let first = upcoming.first {
                            Text("下次复习 · " + first.due.formatted(date: .abbreviated, time: .shortened))
                                .font(.subheadline)
                        }
                    }
                    .studyPanel()
                }
                ForEach(changed) { card in
                    changedSource(card)
                }
                if !upcoming.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("接下来").font(.headline)
                        ForEach(upcoming) { card in
                            HStack {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(card.item.question)
                                    Text(
                                        "已复习 \(card.reviewCount) 次 · "
                                            + card.due.formatted(date: .abbreviated, time: .shortened)
                                    )
                                    .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("归档") { model.archive(card) }.font(.subheadline)
                                    .accessibilityIdentifier("archive.\(card.id)")
                            }
                        }
                    }
                    .studyPanel()
                }
                if !archived.isEmpty {
                    DisclosureGroup("归档卡片 · \(archived.count)") {
                        ForEach(archived) { card in
                            HStack {
                                Text(card.item.question).font(.subheadline)
                                Spacer()
                                Button("恢复") { model.archive(card) }
                                    .accessibilityIdentifier("unarchive.\(card.id)")
                            }.padding(.top, 10)
                        }
                    }
                    .studyPanel()
                }
                Text("使用固定复习间隔，评分只保存在此设备。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func collectionPicker(_ sets: [Date: [ReviewCard]], label: String, latest: Date?) -> some View {
        HStack(spacing: 12) {
            Menu {
                if latest != nil {
                    Button("当前笔记本") { scope = .current }
                }
                Button("全部卡片") { scope = .all }
                ForEach(sets.keys.sorted(by: >), id: \.self) { date in
                    Button(batchLabel(date, sets[date] ?? [])) { scope = .batch(date) }
                }
            } label: {
                HStack {
                    Image(systemName: "rectangle.stack")
                    Text(label).lineLimit(2)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                }
                .padding(14).background(Style.tint, in: .rect(cornerRadius: 14))
            }
            .accessibilityIdentifier("review.batches")
            if let latest, let recent = sets[latest] {
                Button {
                    scope = .batch(latest)
                } label: {
                    VStack(spacing: 3) {
                        Text("最新一批")
                        Text("\(recent.filter { !$0.archived }.count) 张").font(.caption)
                    }
                    .fixedSize().frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("review.latest")
            }
        }
        .font(.subheadline.weight(.medium))
    }

    private func changedSource(_ card: ReviewCard) -> some View {
        let state = overview.analyses.first { $0.pageID == card.item.source.pageID }?.state
        return VStack(alignment: .leading, spacing: 12) {
            if state?.isProcessing == true {
                HStack {
                    ProgressView()
                    Text("正在核对卡片来源")
                }
                Text(card.item.question).font(.headline)
            } else {
                Label(
                    state == .failed ? "来源核对失败，复习已暂停" : "来源已变化，复习已暂停",
                    systemImage: "exclamationmark.circle"
                )
                .foregroundStyle(Color(red: 0.65, green: 0.32, blue: 0.03)).font(.subheadline.weight(.medium))
                Text(card.item.question).font(.headline)
                Text("原答案 · " + card.item.answer)
                SourceButton(item: card.item, locate: locate)
                if card.batch != nil {
                    Text("参考答案可能有误，请核对笔记原文。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                HStack {
                    Button("归档卡片") { model.archive(card) }.accessibilityIdentifier("archive.\(card.id)")
                    Spacer()
                    Button(card.item.reference?.source.isCurrent == false ? "保留原卡并移除失效引用" : "保留原卡") {
                        model.keep(card)
                    }.buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("keep.\(card.id)")
                }
            }
        }
        .studyPanel()
    }
}

private extension Exercise.Kind {
    var title: String {
        switch self {
        case .choice: "单选"
        case .cloze: "填空"
        case .translate: "翻译"
        case .compare: "辨析"
        case .correct: "改错"
        case .apply: "应用"
        case .recall: "简答"
        }
    }
}

private extension AnswerFeedback.Verdict {
    var title: String {
        switch self {
        case .correct: "回答正确"
        case .partial: "部分正确"
        case .incorrect: "还需练习"
        case .unsure: "需要自行核对"
        }
    }
}

// Resolved options are disabled but still need full contrast for comparison.
private struct ChoiceStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.72 : 1)
    }
}

private struct RecallCard: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    let card: ReviewCard
    let remaining: Int
    let model: StudyModel
    let access: LessonAccess
    let locate: (SourceLocation) -> Void
    @State private var revealed = false
    @State private var confirmingWithdrawal = false
    @State private var eventID = UUID()
    @State private var options = [String]()
    @State private var selection: String?
    @State private var response = ""
    @State private var advice: AnswerFeedback?
    @State private var checking = false
    @State private var couldNotCheck = false
    @State private var task: Task<Void, Never>?
    @FocusState private var writing: Bool

    private var responseText: String { response.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func reveal() {
        writing = false
        revealed = true
    }

    private func check(_ service: CloudLesson?) {
        guard !checking, !revealed else { return }
        let answer = responseText
        reveal()
        checking = true
        task = Task {
            defer { checking = false }
            do {
                advice = try await model.feedback(for: card, answer: answer, access: access, recipient: service)
            } catch {
                if !Task.isCancelled { couldNotCheck = true }
            }
        }
    }

    private func option(_ text: String, index: Int) -> some View {
        let correct = revealed && text == card.item.answer
        let missed = revealed && selection == text && !correct
        let color = correct ? Style.accent : missed ? Color(red: 0.70, green: 0.16, blue: 0.16) : Style.ink
        return Button {
            selection = text
            reveal()
        } label: {
            HStack(spacing: 12) {
                if correct || missed {
                    Image(systemName: correct ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.title2).accessibilityHidden(true)
                } else {
                    Text(["A", "B", "C", "D"][index]).font(.subheadline.bold())
                        .frame(width: 24, height: 24).background(Style.tint, in: .circle)
                }
                Text(text).font(.body.weight(.medium)).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if selection == text { Text("你的选择").font(.caption) }
            }
            .foregroundStyle(color).padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(color.opacity(correct || missed ? 0.10 : 0.035), in: .rect(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(ChoiceStyle()).disabled(revealed)
        .accessibilityValue(correct ? "正确选项" : missed ? "选择有误" : "")
        .accessibilityIdentifier("review.option.\(index)")
    }

    @ViewBuilder private var answerEntry: some View {
        if let exercise = card.item.exercise {
            if exercise.kind == .choice {
                VStack(spacing: 8) {
                    ForEach(Array(options.enumerated()), id: \.offset) { index, text in
                        option(text, index: index)
                    }
                }
                .onAppear { if options.isEmpty { options = exercise.choices.shuffled() } }
            } else if !revealed {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("写下你的回答，也可以在心里作答", text: $response, axis: .vertical)
                        .lineLimit(1...5).textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .focused($writing)
                        .accessibilityIdentifier("review.response")
                    if !responseText.isEmpty {
                        if responseText.count > 400 || responseText.utf8.count > 1600 {
                            Text("点评最多支持 400 字，仍可直接对照答案。").font(.footnote).foregroundStyle(.secondary)
                        } else if let service = access.reviewer(for: card.item) {
                            Text("点下方按钮会把本题、参考答案和你的作答发给\(service.recipient)，使用 1 次请求。")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button("发送给\(service.name)点评") { check(service) }
                                .buttonStyle(.bordered).accessibilityIdentifier("review.feedback")
                        } else if DeviceProposal.available {
                            Button("请本机模型点评") { check(nil) }
                                .buttonStyle(.bordered).accessibilityIdentifier("review.feedback")
                        } else {
                            Text("作答留在本机，显示答案后可以自行核对。").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            } else if !responseText.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("你的作答").font(.caption).foregroundStyle(.secondary)
                    Text(responseText)
                }
            }
        }
    }

    @ViewBuilder private var explanation: some View {
        if let exercise = card.item.exercise {
            VStack(alignment: .leading, spacing: 8) {
                if let selection {
                    Text(selection == card.item.answer ? "选对了" : "再想想这两个选项的区别")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("review.result")
                } else {
                    Text("答案解析").font(.subheadline.weight(.semibold))
                }
                Text(exercise.explanation).font(.body).accessibilityIdentifier("review.explanation")
                if checking {
                    HStack { ProgressView(); Text("正在点评…") }.font(.subheadline)
                } else if let advice {
                    Divider()
                    Text("作答点评 · " + advice.verdict.title).font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("review.verdict")
                    Text(advice.comment).accessibilityIdentifier("review.comment")
                } else if couldNotCheck {
                    Text("这次没能完成点评，可以自行对照参考答案。").font(.footnote).foregroundStyle(.secondary)
                }
                Text("模型可能有误。可回看原文，按实际掌握程度自行评分。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var gradeColumns: [GridItem] {
        let count = typeSize.isAccessibilitySize ? 1 : (sizeClass == .compact || typeSize > .xLarge ? 2 : 4)
        return Array(repeating: GridItem(.flexible(), spacing: 10), count: count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: card.item.exercise == nil ? 20 : 14) {
            HStack(spacing: 10) {
                if let exercise = card.item.exercise {
                    Text(exercise.kind.title).font(.caption.bold()).foregroundStyle(Style.accent)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Style.tint, in: .capsule)
                        .accessibilityIdentifier("review.kind")
                }
                Text("待复习 · \(remaining) 张").font(.subheadline.weight(.medium)).foregroundStyle(Style.accent)
                Spacer()
                Button("归档卡片") { model.archive(card) }
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("archive.\(card.id)")
            }
            if let batch = card.batch {
                Text(card.item.method.origin + " · " + card.item.source.notebookTitle + " · 第 \(card.item.source.pageNumber) 页 · "
                     + batch.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("review.origin")
            }
            Text(card.item.question).font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: card.item.exercise == nil ? 85 : 54, alignment: .center)
                .multilineTextAlignment(.center).foregroundStyle(Style.ink)
                .accessibilityIdentifier("review.prompt")
            if !card.item.source.isCurrent {
                Text("原文已变更，正在复习保留的旧卡片。").font(.footnote).foregroundStyle(.secondary)
            }
            answerEntry
            if revealed {
                Divider()
                if card.item.exercise != nil {
                    Text("参考答案").font(.caption).foregroundStyle(.secondary)
                }
                Text(card.item.answer).font(card.item.answer.count > 28 ? .title3.weight(.medium) : .title.bold())
                    .frame(maxWidth: .infinity).foregroundStyle(Style.accent)
                    .accessibilityIdentifier("review.answer")
                explanation
                ForEach(card.item.objectives, id: \.self) { goal in
                    Label(goal, systemImage: "target").font(.subheadline).foregroundStyle(.secondary)
                }
                SourceButton(item: card.item, locate: locate)
                if card.item.paperID != nil {
                    Button("题目或解析有误，退回待补") { confirmingWithdrawal = true }
                        .font(.footnote).accessibilityIdentifier("paper.withdraw")
                        .confirmationDialog("将这道题退回待补？", isPresented: $confirmingWithdrawal, titleVisibility: .visible) {
                            Button("退回待补", role: .destructive) {
                                task?.cancel()
                                model.withdraw(card)
                            }.accessibilityIdentifier("paper.withdraw.confirm")
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("本题将退出复习，保留以往评分。下次组卷会重新核对来源。此操作仅在本机进行。")
                        }
                }
                LazyVGrid(columns: gradeColumns, spacing: 10) {
                    ForEach(ReviewGrade.allCases, id: \.self) { grade in
                        Button {
                            model.rate(card, grade: grade, event: eventID)
                        } label: {
                            VStack(spacing: 6) {
                                Text(grade.title).font(.body.weight(.medium))
                                Text(grade.delay).font(.caption)
                            }
                            .frame(maxWidth: .infinity).frame(minHeight: 68)
                            .foregroundStyle(grade == .good ? Color.white : Style.accent)
                            .background(
                                grade == .good ? Style.accent : Style.tint, in: .rect(cornerRadius: 14))
                        }
                        .buttonStyle(.plain).accessibilityIdentifier("grade.\(grade.rawValue)")
                    }
                }
            } else {
                Button {
                    reveal()
                } label: {
                    Text("显示答案").frame(maxWidth: .infinity, minHeight: 36).font(.headline)
                }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("review.reveal")
            }
        }
        .studyPanel()
        .onDisappear { task?.cancel() }
    }
}

struct ReviewHistory: View {
    let entries: [ReviewEntry]

    var body: some View {
        if entries.isEmpty {
            ContentUnavailableView(
                "还没有复习记录", systemImage: "clock",
                description: Text("完成一次评分后，可以在这里查看下次复习时间。"))
        } else {
            Text("最近 \(entries.count) 条复习记录").font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(entries) { entry in
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(entry.reviewedAt.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(entry.grade.title).foregroundStyle(Style.accent).fontWeight(.semibold)
                    }.font(.subheadline)
                    Text(entry.question).font(.headline)
                    Text("下次复习 · " + entry.nextDue.formatted(date: .abbreviated, time: .shortened))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .studyPanel()
            }
        }
    }
}
