import EncreCore
import SwiftUI

/// Each chapter request still requires explicit consent for the visible excerpts.
struct DeepSeekPreview: View {
    let library: Library
    let outline: NotebookOutline
    @Environment(\.dismiss) private var dismiss
    @State private var start: Int
    @State private var end: Int
    @State private var configuring = false
    @Environment(\.scenePhase) private var phase
    @State private var request: Task<Void, Never>?
    @State private var failure: String?

    init(library: Library, outline: NotebookOutline) {
        self.library = library
        self.outline = outline
        let limit = DeepSeekSelection.pageLimit
        let first = outline.pages.count <= limit ? 1 : min(library.index + 1, outline.pages.count)
        _start = State(initialValue: first)
        _end = State(initialValue: min(outline.pages.count, first + limit - 1))
    }

    var body: some View {
        let selection = DeepSeekSelection(outline, range: start...end)
        NavigationStack {
            List {
                Section("一次性云端分章") {
                    Text("DeepSeek 将收到下方列出的页码和文字，包括可能含有的手写识别、教材正文、扫描文字和旁注。请先检查内容。不会发送原图、PDF 文件、书名或手动章节名。")
                    Text(
                        "请求直达 api.deepseek.com，使用 deepseek-flash，可能按用量收费。结果会替换上一次云端建议，仅在本次应用运行期间保留。手动分章和改名优先。"
                    )
                    .foregroundStyle(.secondary)
                }
                Section("范围 · 每次最多 \(DeepSeekSelection.pageLimit) 页") {
                    Picker(
                        "起始页",
                        selection: Binding(
                            get: { start },
                            set: { first in
                                start = first
                                end = min(outline.pages.count, first + DeepSeekSelection.pageLimit - 1)
                            })
                    ) {
                        ForEach(1...outline.pages.count, id: \.self) { Text("第 \($0) 页") }
                    }
                    Picker("结束页", selection: $end) {
                        ForEach(
                            start...min(outline.pages.count, start + DeepSeekSelection.pageLimit - 1),
                            id: \.self
                        ) { Text("第 \($0) 页") }
                    }
                    Text("只发送已收录页，每页最多 3 行，每行最多 120 字。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let selection {
                    Section("将发送的原文 · \(selection.excerpts.count) 页") {
                        ForEach(selection.excerpts, id: \.page) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text("第 \(item.page) 页").font(.caption.bold()).foregroundStyle(Style.accent)
                                Text(verbatim: item.lines.joined(separator: "\n"))
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("deepseek.preview.\(item.page)")
                        }
                    }
                    Section {
                        if let saved = library.connection, saved.service == .deepseek {
                            Label("DeepSeek · •••• \(saved.suffix)", systemImage: "key")
                                .foregroundStyle(Style.accent)
                        } else {
                            Button("连接 DeepSeek") { configuring = true }.accessibilityIdentifier("deepseek.settings")
                        }
                        if request != nil {
                            ProgressView("正在核对主题与原文…")
                        } else {
                            Button("同意并发送这 \(selection.excerpts.count) 页", systemImage: "paperplane") {
                                submit(selection)
                            }
                            .disabled(library.connection?.service != .deepseek || phase != .active)
                            .accessibilityIdentifier("deepseek.send")
                        }
                    } footer: {
                        Text("仅本次发送上述文字。关闭预览不会触发上传，失败不会自动重发。")
                    }
                } else {
                    Text("该范围内暂无可用原文。")
                }
            }
            .disabled(request != nil)
            .navigationTitle("预览发送内容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        request?.cancel()
                        dismiss()
                    }
                    .accessibilityIdentifier("deepseek.cancel")
                }
            }
            .alert(
                "已保留原目录",
                isPresented: Binding(
                    get: { failure != nil }, set: { if !$0 { failure = nil } })
            ) {
                Button("好") {}
            } message: {
                Text(failure ?? "")
            }
        }
        .sheet(isPresented: $configuring) { SettingsScreen(library: library, entry: .chapters) }
        .onChange(of: phase) { _, phase in if phase == .background { request?.cancel() } }
        .onDisappear { request?.cancel() }
    }

    private func submit(_ selection: DeepSeekSelection) {
        guard request == nil else { return }
        guard let connection = library.connection, connection.service == .deepseek else { return }
        request = Task {
            defer { request = nil }
            do {
                let credential = try await library.keychain.key(for: connection)
                guard phase == .active, library.connection == connection else { return }
                try Task.checkCancellation()
                try await library.requestReading(selection, book: outline.notebookID, key: credential)
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case DeepSeekError.invalidResponse:
                    failure = "返回的主题或来源未通过校验。"
                case DeepSeekError.invalidInput:
                    failure = "请检查密钥或缩小页码范围。"
                case DeepSeekError.http(let status):
                    failure = "DeepSeek 请求未完成（HTTP \(status)）。"
                case StudyError.outdated:
                    failure = "页面已变化，请关闭后重新预览。"
                default:
                    failure = "暂时无法完成请求，请检查网络。"
                }
            }
        }
    }
}
