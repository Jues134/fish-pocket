import SwiftUI

/// A conversation as a Markdown file: to keep, to send to someone, or to hand to another agent.
/// The computer writes it from its own record, so all of the conversation is in it, not only what
/// has been loaded here.
struct RemoteExportSheet: View {
    let model: RemoteSessionModel
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var turns = 0
    @State private var tools = Tools.compact
    @State private var thinking = false
    @State private var result: Export?
    @State private var working = false
    @State private var failure: String?

    private enum Tools: String, CaseIterable, Identifiable {
        case none, compact, summary, full
        var id: Self { self }
        var title: LocalizedStringKey {
            switch self {
            case .none: "不包含"
            case .compact: "只写做了什么"
            case .summary: "带上简要结果"
            case .full: "带上全部结果"
            }
        }
    }

    private struct Export {
        let name: String
        let text: String
        let turns: Int
        let total: Int
        let tokens: Int

        init?(_ json: JSON) {
            guard let text = json["markdown"].string else { return nil }
            self.text = text
            let given = json["file_name"].string ?? ""
            name = given.isEmpty ? "conversation.md" : given
            turns = json["included_turns"].int ?? 0
            total = json["total_turns"].int ?? 0
            tokens = json["estimated_tokens"].int ?? 0
        }
    }

    private struct Choice: Hashable { let turns: Int; let tools: Tools; let thinking: Bool }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("范围", selection: $turns) {
                        Text("全部对话").tag(0)
                        ForEach([1, 5, 10, 20, 50], id: \.self) { Text("最近 \($0) 轮").tag($0) }
                    }
                    .pickerValueTint()
                    Picker("工具调用", selection: $tools) { ForEach(Tools.allCases) { Text($0.title).tag($0) } }.pickerValueTint()
                    Toggle("包含思考过程", isOn: $thinking)
                } footer: {
                    if let result { Text("共 \(result.total) 轮，导出 \(result.turns) 轮，约 \(result.tokens.formatted(.number.notation(.compactName))) Token。") }
                }
                .groupedRow()
                Section {
                    if let result {
                        NavigationLink { RemoteExportPreview(text: result.text) } label: { RemoteActionLabel(title: "预览", icon: "doc.text") }
                        Button { share(result) } label: { RemoteActionLabel(title: "分享文件", icon: "square.and.arrow.up") }
                        Button {
                            copyToPasteboard(result.text)
                            RemoteStats.record("export", ["how": "copy"])
                        } label: { RemoteActionLabel(title: "复制全文", icon: "doc.on.doc") }
                    } else if let failure {
                        Label(failure, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Palette.ink)
                    } else {
                        HStack(spacing: 10) { ProgressView(); Text("正在从电脑读取…").foregroundStyle(Palette.secondary) }
                    }
                } footer: {
                    Text("导出的是 Markdown 文件，里面有对话原文，可能包含代码和文件内容，分享前先看一眼。")
                }
                .disabled(working)
                .groupedRow()
            }
            .groupedList()
            .navigationTitle("导出对话")
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
        }
        .inkTint()
        .presentationDetents([.medium, .large])
        .task(id: Choice(turns: turns, tools: tools, thinking: thinking)) { await load() }
    }

    private func load() async {
        working = true
        failure = nil
        defer { if !Task.isCancelled { working = false } }
        var request: [String: JSON] = [
            "session_id": .string(model.own), "include_metadata": true, "include_user_attachments": true, "include_plans": true, "include_compactions": false,
            "include_thinking": .bool(thinking), "include_tools": .bool(tools != .none),
        ]
        if turns > 0 { request["max_turns"] = .number(Double(turns)) }
        if tools != .none { request["tool_detail"] = .string(tools.rawValue) }
        do {
            let value = try await app.remote.links.call(model.deviceId, RemoteService.device, "export_session_context", .object(request), timeout: .seconds(90))
            guard !Task.isCancelled else { return }
            guard let export = Export(value) else { throw RemoteError.unreadable }
            result = export
        } catch {
            let problem = RemoteError(error)
            guard !Task.isCancelled, problem.kind != .cancelled else { return }
            result = nil
            failure = problem.message
        }
    }

    private func share(_ export: Export) {
        guard let file = try? RemoteFileFetch.temporaryCopy(Data(export.text.utf8), name: export.name, mediaType: "text/markdown") else { return }
        RemoteStats.record("export", ["how": "share"])
        presentShareSheet([file])
    }
}

private struct RemoteExportPreview: View {
    let text: String

    var body: some View {
        // As it is written: laying out a whole conversation's Markdown would take long, and the file is this text.
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : String(line)).font(.footnote.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
        }
        .background(Palette.background)
        .navigationTitle("预览")
        .navigationBarTitleDisplayMode(.inline)
    }
}
