import SwiftUI

/// Walks the folders of a computer to one to work in.
struct RemoteFolderPicker: View {
    let deviceId: String
    let start: String
    let pick: (String) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var path: String?
    @State private var parent: String?
    @State private var entries: [RemoteFileEntry]?
    @State private var failure: String?
    @State private var naming = false
    @State private var folderName = ""

    var body: some View {
        NavigationStack {
            List {
                if entries != nil {
                    Section {
                        if let parent {
                            Button { open(parent) } label: { Label("上一级", systemImage: "arrow.turn.left.up").foregroundStyle(Palette.ink) }
                        }
                        ForEach((entries ?? []).filter(\.isDirectory)) { entry in
                            Button { open(entry.path) } label: {
                                HStack {
                                    Label(entry.name, systemImage: "folder.fill").foregroundStyle(Palette.ink).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Palette.faint)
                                }
                            }
                        }
                        Button { folderName = ""; naming = true } label: { Label("新建文件夹", systemImage: "folder.badge.plus").foregroundStyle(Palette.ink) }
                    } header: {
                        Text(path ?? "").font(.footnote.monospaced()).textCase(nil).lineLimit(2).truncationMode(.head)
                    }
                    .groupedRow()
                }
            }
            .groupedList()
            .overlay { if entries == nil { RemoteFolderState(entries: nil, shown: false, failure: failure) { open(path ?? start) } } }
            .navigationTitle("选择文件夹")
            .navigationBarTitleDisplayMode(.inline)
            .steadyBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("用这个") { if let path { pick(path) }; dismiss() }.disabled(entries == nil)
                }
            }
        }
        .inkTint()
        .task { await load(start) }
        .alert("新建文件夹", isPresented: $naming) {
            TextField("名称", text: $folderName).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("新建") { Task { await make() } }
                .alertActionDisabled(!RemoteFolder.canBeName(folderName))
        }
    }

    /// The new folder is most likely the one to use: it opens.
    private func make() async {
        guard let path else { return }
        do { await load(try await RemoteFolder.make(folderName.trimmingCharacters(in: .whitespacesAndNewlines), in: path, on: deviceId)) } catch {
            app.showToast(RemoteError(error).message, tone: .warning)
        }
    }

    private func open(_ path: String) { Task { await load(path) } }

    private func load(_ target: String) async {
        failure = nil
        do {
            let folder = try await RemoteFolder.list(target, on: deviceId)
            (path, parent, entries) = (folder.path, folder.parent == folder.path ? nil : folder.parent, folder.entries)
        } catch {
            let problem = RemoteError(error)
            guard problem.kind != .cancelled else { return }
            // Gone, or not to be read: the home folder is always a place to start from.
            if entries == nil, target != "~" { await load("~"); return }
            if entries == nil { failure = problem.message }
        }
    }
}
