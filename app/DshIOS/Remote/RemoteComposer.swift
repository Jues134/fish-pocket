import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The input of a remote conversation: the same bar as a local one (＋, the text, send or stop),
/// with what the agent on the computer offers in the ＋ tray: pictures and files where it takes
/// them, its model and permission, and its slash commands as the draft starts with `/`. While the
/// agent works a message goes into that work, or, with a long press on send, waits for its end.
/// The page a session starts on writes in the same bar (`RemoteNewSession`).
struct RemoteComposer<Model: RemoteComposing>: View {
    @Bindable var model: Model
    let openOptions: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool
    @State private var commandsHeight: CGFloat = 220
    @State private var showTray = false
    @State private var showPhotos = false
    @State private var showCamera = false
    @State private var showFiles = false
    @State private var photos: [PhotosPickerItem] = []
    /// What the tray was left for: a picker or a sheet, which can only come up once it is gone.
    @State private var afterTray: (() -> Void)?
    /// The keyboard was up when the tray opened: it comes back when the tray, or a picker
    /// reached from it, closes.
    @State private var refocus = false
    /// Videos still coming out of the photo library: each shows as a reading chip until it
    /// joins the attachments (or is refused for its size).
    @State private var reading: [ReadingMovie] = []
    @State private var finder = RemoteMentionFinder()
    @State private var showOrches = false
    /// The microphone button found no speech service set up: its settings, as a sheet.
    @State private var voiceSetup = false
    @State private var microphoneOff = false

    private var voice: VoiceInput { model.voice }

    private struct ReadingMovie: Identifiable {
        let id = UUID()
        /// The library video it is, for the tray's photo row.
        var asset: String?
        var progress: Progress?
        var fraction: Double?
    }

    private static var maxFiles: Int { 10 }

    /// What is being typed after an `@`; nil once it names something picked already.
    private var mentionQuery: String? {
        guard let query = RemoteMentions.query(in: model.draft), !model.mentions.contains(where: { $0.label == query }) else { return nil }
        return query
    }

    private var empty: Bool {
        model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.attachments.isEmpty && model.quotes.isEmpty
    }

    var body: some View {
        let suggestions = focused ? model.suggestions(for: model.draft) : []
        let naming = focused && suggestions.isEmpty ? mentionQuery : nil
        VStack(alignment: .leading, spacing: 8) {
            if !suggestions.isEmpty { commandPanel(suggestions) }
            if let naming {
                RemoteMentionPanel(finder: finder, query: naming, deviceId: model.deviceId, cwd: model.cwd, session: model.sessionId) { mention in
                    model.draft = RemoteMentions.fill(model.draft, with: mention)
                    if !model.mentions.contains(where: { $0.id == mention.id }) { model.mentions.append(mention) }
                } setUp: {
                    focused = false
                    showOrches = true
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                // Held, the bar *is* the recording bar: what is attached steps aside with the text.
                if voice.phase == .idle {
                    if !model.attachments.isEmpty || !reading.isEmpty { rail }
                    QuoteRail(quotes: model.quotes) { model.removeQuote(at: $0) }
                        .padding(.horizontal, 13)
                        .padding(.top, model.quotes.isEmpty ? 0 : 6)
                }
                if let hint = commandHint {
                    Text(hint).font(.footnote).foregroundStyle(Palette.secondary).padding(.horizontal, 17).padding(.top, 4)
                }
                HStack(alignment: .bottom, spacing: 6) {
                    plusButton.holdHidden(voice.phase != .idle)
                    if voice.mode {
                        if VoiceInput.ready {
                            HoldToTalk(voice: voice, begin: beginHold, release: releaseHold)
                                .padding(.vertical, 2)
                        } else {
                            voiceSetupPrompt.padding(.vertical, 2)
                        }
                    } else {
                        TextField(placeholder, text: $model.draft, axis: .vertical)
                            .font(.callout)
                            .lineLimit(1...5)
                            .focused($focused)
                            .disabled(model.sending)
                            .returnKeySends(focused: focused) {
                                guard !empty, model.canSend || model.sendWaits, reading.isEmpty else { return }
                                Haptics.tap()
                                Task { await model.send() }
                            }
                            .inkTint()
                            .padding(.vertical, 11)
                            // Down to the bar's own edges.
                            .focusesOnTap($focused, beyond: 5)
                    }
                    voiceToggle
                    mainButton.holdHidden(voice.phase != .idle)
                }
            }
            .padding(5)
            // While held, the bar's own fill over the surface: the waveform's ink, red to cancel.
            .background {
                if let holdFill {
                    RoundedRectangle(cornerRadius: 28, style: .continuous).fill(holdFill)
                }
            }
            // The bar turns at the touch; only letting go eases back.
            .animation(voice.holding ? nil : .snappy(duration: 0.18), value: voice.phase)
            .animation(.snappy(duration: 0.18), value: voice.cancelArmed)
            .composerSurface()
        }
        .onChange(of: model.quoteRequest) { focused = true }
        // Anything that brings the keyboard back shows the text.
        .onChange(of: focused) { _, now in if now { voice.mode = false } }
        // A call or the app leaving the foreground ends the hold without a touch-up: throw it away.
        .onChange(of: scenePhase) { _, phase in if phase != .active { voice.cancel() } }
        .onDisappear { voice.cancel() }
        .sheet(isPresented: $voiceSetup) {
            NavigationStack {
                VoiceInputSettingsPage { voiceSetup = false }
                .closeButton { voiceSetup = false }
            }
        }
        .alert("麦克风权限已关闭", isPresented: $microphoneOff) {
            Button("取消", role: .cancel) {}
            Button("去设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
        } message: {
            Text("按住说话需要用麦克风，请在系统设置里打开。")
        }
        // The command list is read the first time a draft could name one.
        .task(id: model.draft.hasPrefix("/") && model.canCommand) {
            if model.draft.hasPrefix("/"), model.commands.isEmpty { await model.loadCommands() }
        }
        .sheet(isPresented: trayShown(sizeClass != .regular), onDismiss: trayClosed) { tray() }
        // A popover has no `onDismiss`. A picker presented before its dismissal ends never shows.
        .onChange(of: showTray) { _, open in
            guard !open, sizeClass == .regular else { return }
            Task {
                try? await Task.sleep(for: .milliseconds(450))
                trayClosed()
            }
        }
        .onChange(of: pickerUp) { _, open in
            guard !open else { return }
            if refocus { focused = true }
            refocus = false
        }
        // The library's own identifiers (`photoLibrary`), so the tray's photo row shows these ticked.
        .photosPicker(isPresented: $showPhotos, selection: $photos, maxSelectionCount: max(1, Self.maxFiles - model.attachments.count - reading.count), matching: .any(of: [.images, .videos]), preferredItemEncoding: .current, photoLibrary: .shared())
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            Task { await add(photos: items) }
        }
        .sheet(isPresented: $showOrches, onDismiss: { focused = true }) { SheetStack { RemoteOrchesPage() } }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                guard model.attachments.count + reading.count < Self.maxFiles else {
                    app.showToast(Self.tooMany)
                    return
                }
                guard let jpeg = Self.jpeg(image) else { return }
                model.attachments.append(RemoteUpload(name: "photo-\(model.attachments.count + 1).jpg", mediaType: "image/jpeg", data: jpeg))
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { add(files: urls) }
        }
    }

    /// Why sending waits, where it does; the draft is taken either way.
    private var placeholder: LocalizedStringKey {
        if model.struggling { return "正在连接…" }
        return model.busy && !model.canSend ? "智能体正在工作…" : "发消息"
    }

    // MARK: Parts

    private var plusButton: some View {
        Button {
            refocus = focused
            showTray = true
        } label: {
            Image(systemName: "plus").font(.system(size: 17, weight: .medium)).foregroundStyle(Palette.ink)
                .frame(width: 38, height: 38).background(Palette.control, in: Circle())
                .hitTarget()
        }
        .disabled(model.sending || (!model.canAttach && !model.canChoose && !model.canCommand))
        .accessibilityLabel("添加附件、调用指令、切换模型")
        // A bottom sheet on a phone; with room to spare, a popover at the button (as `ComposerView` does).
        .popover(isPresented: trayShown(sizeClass == .regular), arrowEdge: .bottom) {
            tray(popover: true).frame(width: 380)
                // iPadOS 26 leaves a popover that is up in the light or dark look it opened with.
                .preferredColorScheme(colorScheme)
                // A popover already sits above the keyboard; iPadOS 26 in landscape still hands
                // its content the keyboard's inset.
                .ignoresSafeArea(.keyboard)
        }
    }

    /// One state, shown in whichever form the width calls for.
    private func trayShown(_ here: Bool) -> Binding<Bool> {
        Binding(get: { here && showTray }, set: { if !$0 { showTray = false } })
    }

    private func tray(popover: Bool = false) -> some View {
        RemoteComposerTray(
            model: model, popover: popover, recent: libraryDraft,
            photos: { leaveTray { showPhotos = true } },
            camera: { leaveTray { showCamera = true } },
            files: { leaveTray { showFiles = true } },
            options: { leaveTray(then: openOptions) },
            commands: {
                leaveTray {
                    if model.draft.isEmpty { model.draft = "/" }
                    focused = true
                }
            },
            mention: {
                leaveTray {
                    if RemoteMentions.query(in: model.draft) == nil { model.draft += model.draft.isEmpty || model.draft.last?.isWhitespace == true ? "@" : " @" }
                    focused = true
                }
            }
        )
    }

    /// Leave the tray for a picker or a sheet, which can only present once the tray is gone.
    private func leaveTray(then next: @escaping () -> Void) {
        afterTray = next
        showTray = false
    }

    private func trayClosed() {
        if let next = afterTray {
            afterTray = nil
            next()
            // A picker gives the keyboard back when it closes; anything else keeps it as it left it.
            if !pickerUp { refocus = false }
            return
        }
        if refocus { focused = true }
        refocus = false
    }

    private var pickerUp: Bool { showPhotos || showCamera || showFiles }

    /// While the agent works, stop stays one tap away: alone with an empty draft, beside send once there is text.
    @ViewBuilder
    private var mainButton: some View {
        HStack(spacing: 0) {
            if model.busy {
                Button { Haptics.firm(); Task { await model.interrupt() } } label: {
                    Image(systemName: "stop.fill").font(.system(size: 13)).foregroundStyle(empty ? Palette.onInk : Palette.ink)
                        .frame(width: 38, height: 38).background(empty ? Palette.ink : Palette.control, in: Circle())
                        .hitTarget()
                }
                .disabled(!model.canInterrupt)
                .keyboardShortcut(".", modifiers: .command)
                .accessibilityLabel("停止生成")
            }
            if !voice.mode && (!empty || (!model.busy && !micOffered)) {
                let ready = !empty && (model.canSend || model.sendWaits) && reading.isEmpty
                Button { Haptics.tap(); Task { await model.send() } } label: {
                    Image(systemName: queues ? "clock" : "arrow.up").font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(ready ? Palette.onInk : Palette.faint)
                        .opacity(model.sending ? 0 : 1)
                        .overlay { if model.sending { ProgressView().controlSize(.small) } }
                        .frame(width: 38, height: 38)
                        .background(ready ? Palette.ink : Palette.control, in: Circle())
                        .hitTarget()
                }
                .disabled(!ready)
                .keyboardShortcut(.return, modifiers: .command)
                .contextMenu {
                    // The other way, a long press away, as in a conversation on this phone.
                    if choosesDelivery {
                        Button { Task { await model.send(.queue) } } label: { Label("排队发送", systemImage: "clock") }
                    }
                }
                .accessibilityLabel(queues ? "排队发送" : "发送消息")
                .accessibilityHint(choosesDelivery ? "长按可排队发送" : "")
            }
        }
    }

    // MARK: Voice

    /// Nothing typed: the microphone is offered, where send would stand greyed out.
    private var micOffered: Bool { model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The bar's fill while held: the waveform's ink, red once letting go would cancel.
    private var holdFill: Color? {
        guard voice.holding else { return nil }
        return voice.cancelArmed ? .red : Palette.ink
    }

    /// Microphone into voice mode, keyboard back out of it.
    @ViewBuilder
    private var voiceToggle: some View {
        if voice.mode {
            Button {
                Haptics.select()
                voice.mode = false
                // The text field is only now coming back: focus it once it is on screen.
                DispatchQueue.main.async { focused = true }
            } label: {
                Image(systemName: "keyboard").font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.ink)
                    .frame(width: 38, height: 38).background(Palette.control, in: Circle())
                    .hitTarget()
            }
            .accessibilityLabel("切换到键盘输入")
            .holdHidden(voice.phase != .idle)
        } else if micOffered {
            Button {
                Haptics.select()
                focused = false
                voice.mode = true
            } label: {
                Image(systemName: "wave.3.right").font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.ink)
                    .frame(width: 38, height: 38).background(Palette.control, in: Circle())
                    .hitTarget()
            }
            .accessibilityLabel("切换到语音输入")
        }
    }

    /// Voice mode without a speech service set up: the bar says so and opens the setup.
    private var voiceSetupPrompt: some View {
        Button {
            Haptics.select()
            voiceSetup = true
        } label: {
            Text("配置语音转文字")
                .font(.callout.weight(.medium))
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func beginHold() {
        // The call has the microphone.
        if CallCenter.shared.active {
            app.showToast(String(localized: "通话中不能按住说话"))
            return
        }
        // The first press asks for the microphone; the system's prompt ends that press.
        switch MicrophoneAccess.state {
        case .granted: break
        case .denied:
            microphoneOff = true
            return
        case .undecided:
            Task { _ = await MicrophoneAccess.request() }
            return
        }
        Task {
            // The buzz says "speak now": it waits for the microphone, not the touch.
            let failure = await voice.begin(live: { Haptics.firm() }, reachedLimit: releaseHold) { error in
                Haptics.error()
                voiceFailed(error)
            }
            if let failure { voiceFailed(failure) }
        }
    }

    private func voiceFailed(_ error: Error) {
        VoiceInputNotice.show(error, app: app) { voiceSetup = true }
    }

    /// Let go: what was heard goes as the message. While it cannot go yet (the computer is being
    /// reached, a video is still being read), it waits in the text for a tap on send.
    private func releaseHold() {
        Task {
            switch await voice.release() {
            case .text(let text):
                let draft = model.draft.trimmingCharacters(in: .whitespacesAndNewlines)
                model.draft = draft.isEmpty ? text : draft + " " + text
                if (model.canSend || model.sendWaits) && reading.isEmpty {
                    Haptics.tap()
                    await model.send()
                } else {
                    voice.mode = false
                }
            case .cancelled: break
            case .tooShort: app.showToast(String(localized: "说话时间太短"))
            case .empty: app.showToast(String(localized: "没有听清，请再说一次"))
            case .failed(let error): voiceFailed(error)
            }
        }
    }

    /// The agent works and takes messages either way: into that work, or after it.
    private var choosesDelivery: Bool { model.canSteer && model.canQueue && !empty }
    /// The agent works and cannot be told anything until it is done: what is sent waits.
    private var queues: Bool { model.busy && !model.canSteer && model.canQueue }

    private var rail: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(model.attachments.enumerated()), id: \.offset) { index, file in
                    HStack(spacing: 6) {
                        if file.mediaType.hasPrefix("image/"), let image = UIImage(data: file.data) {
                            Image(uiImage: image).resizable().scaledToFill().frame(width: 28, height: 28)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else {
                            Image(systemName: "doc").foregroundStyle(Palette.secondary)
                        }
                        Text(file.name).font(.caption).foregroundStyle(Palette.ink).lineLimit(1).frame(maxWidth: 120)
                        Button { model.attachments.remove(at: index) } label: {
                            Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary).hitTarget(30)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("移除 \(file.name)"))
                    }
                    .padding(.leading, 8)
                    .background(Palette.bubble, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                ForEach(reading) { movie in
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(movie.fraction.map { String(localized: "正在读取 \(Int($0 * 100))%") } ?? String(localized: "正在从相册读取…"))
                            .font(.caption).foregroundStyle(Palette.secondary).lineLimit(1).monospacedDigit()
                        Button {
                            movie.progress?.cancel()
                            reading.removeAll { $0.id == movie.id }
                        } label: {
                            Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary).hitTarget(30)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("移除 \(String(localized: "视频"))"))
                    }
                    .padding(.leading, 8)
                    .background(Palette.bubble, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        .padding(.horizontal, 13)
        .padding(.top, 6)
    }

    /// The agent's commands the draft's `/…` could be.
    private func commandPanel(_ commands: [RemoteCommand]) -> some View {
        ScrollView {
            commandRows(commands)
                .background { GeometryReader { proxy in Color.clear.onAppear { commandsHeight = proxy.size.height }.onChange(of: proxy.size.height) { _, height in commandsHeight = height } } }
        }
        // As tall as what it lists, up to where it scrolls.
        .frame(height: min(commandsHeight, 220))
        .scrollBounceBehavior(.basedOnSize)
        .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func commandRows(_ commands: [RemoteCommand]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(commands.prefix(30)) { command in
                Button { pick(command) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "/\(command.name)").font(.subheadline.weight(.medium)).foregroundStyle(command.disabledReason == nil ? Palette.ink : Palette.faint)
                        if let detail = command.disabledReason ?? command.detail, !detail.isEmpty {
                            Text(detail).font(.caption).foregroundStyle(Palette.secondary).lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(command.disabledReason != nil)
            }
        }
        .padding(.vertical, 4)
    }

    /// A command that takes arguments, typed with none yet: what to write after it.
    private var commandHint: String? {
        guard let slash = RemoteSlash(model.draft), !slash.rest.isEmpty,
              slash.rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return model.commands.first { $0.name.lowercased() == slash.command }?.hint
    }

    private func pick(_ command: RemoteCommand) {
        Haptics.select()
        if command.arguments != "none" {
            model.draft = "/\(command.name) "
        } else {
            model.draft = "/\(command.name)"
            Task { await model.send() }
        }
    }

    // MARK: Attachments

    private static var tooMany: String { String(localized: "一次最多发送 \(maxFiles) 个附件") }

    /// The tray's photo row puts photos and videos in this draft, and takes them out again.
    private var libraryDraft: LibraryDraft {
        LibraryDraft(
            assets: { model.attachments.compactMap(\.libraryAsset) + reading.compactMap(\.asset) },
            movies: {
                Set(model.attachments.filter { $0.mediaType.hasPrefix("video/") }.compactMap(\.libraryAsset) + reading.compactMap(\.asset))
            },
            add: { item, asset in
                guard model.attachments.count + reading.count < Self.maxFiles else { return Self.tooMany }
                await add(item, asset: asset)
                return nil
            },
            remove: { asset in
                model.attachments.removeAll { $0.libraryAsset == asset }
                for movie in reading where movie.asset == asset { movie.progress?.cancel() }
                reading.removeAll { $0.asset == asset }
            })
    }

    private func add(photos items: [PhotosPickerItem]) async {
        for item in items {
            guard model.attachments.count + reading.count < Self.maxFiles else { break }
            await add(item, asset: item.itemIdentifier)
        }
    }

    private func add(_ item: PhotosPickerItem, asset: String?) async {
        if item.isMovie {
            // A video goes as a file, under the same size limit as one from Files; a chip shows while it is read.
            let movie = ReadingMovie(asset: asset)
            reading.append(movie)
            Task { await read(item, as: movie.id) }
            return
        }
        guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data),
              let jpeg = Self.jpeg(image) else { return }
        model.attachments.append(RemoteUpload(name: "photo-\(model.attachments.count + 1).jpg", mediaType: "image/jpeg", data: jpeg, libraryAsset: asset))
    }

    /// JPEG at a size any model takes: the original can be tens of megabytes of HEIC.
    private static func jpeg(_ image: UIImage) -> Data? {
        let side = max(image.size.width, image.size.height)
        let scale = min(1, 2048 / max(side, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return scaled.jpegData(compressionQuality: 0.85)
    }

    /// Read one picked video; its chip follows the library's progress and leaves when the file
    /// joins the attachments. A chip removed meanwhile cancels the read.
    private func read(_ item: PhotosPickerItem, as id: UUID) async {
        let watch = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let index = reading.firstIndex(where: { $0.id == id }), let progress = reading[index].progress,
                      progress.totalUnitCount > 0 else { continue }
                reading[index].fraction = progress.fractionCompleted
            }
        }
        defer { watch.cancel() }
        do {
            let url = try await item.loadMovie { progress in
                if let index = reading.firstIndex(where: { $0.id == id }) { reading[index].progress = progress }
            }
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            guard let movie = reading.first(where: { $0.id == id }) else { return }
            reading.removeAll { $0.id == id }
            add(files: [url], from: movie.asset)
        } catch {
            guard reading.contains(where: { $0.id == id }) else { return }
            reading.removeAll { $0.id == id }
            app.showToast(String(localized: "视频读取失败：\(error.localizedDescription)"))
        }
    }

    /// `asset`: the library video these are, read out of the library.
    private func add(files urls: [URL], from asset: String? = nil) {
        for url in urls {
            guard model.attachments.count < Self.maxFiles else {
                app.showToast(Self.tooMany)
                break
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else {
                app.showToast(String(localized: "不能发送文件夹，请添加单个文件"))
                continue
            }
            guard let data = try? Data(contentsOf: url) else { continue }
            let most = RemoteAttachmentUpload.most(for: model.deviceId)
            guard data.count <= most else {
                app.showToast(String(localized: "「\(url.lastPathComponent)」超过 \(most >> 20) MB，没有添加"))
                continue
            }
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            model.attachments.append(RemoteUpload(name: url.lastPathComponent, mediaType: type, data: data, libraryAsset: asset))
        }
    }
}

/// The ＋ tray of a remote conversation, laid out like a conversation's (`ComposerTray`): the
/// library's latest photos, the whole library, the camera and files, then what the agent on the
/// computer offers. A bottom sheet as tall as its rows on a phone (from
/// iOS 18), a popover with room to spare.
private struct RemoteComposerTray<Model: RemoteComposing>: View {
    let model: Model
    let popover: Bool
    let recent: LibraryDraft
    let photos: () -> Void
    let camera: () -> Void
    let files: () -> Void
    let options: () -> Void
    let commands: () -> Void
    let mention: () -> Void
    /// How tall the rows are (`FittedTrayHeight`), from iOS 18.
    @State private var contentHeight: CGFloat?
    @State private var pick = LibraryPick()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.canAttach {
                    Section {
                        RecentPhotos(draft: recent, pick: $pick)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                    Section {
                        HStack(spacing: 10) {
                            TrayTile(title: "照片", systemImage: "photo.on.rectangle", action: photos)
                            TrayTile(title: "相机", systemImage: "camera", action: camera)
                                .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
                            TrayTile(title: "文件", systemImage: "folder", action: files)
                        }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }
                if model.loaded {
                    Section {
                        Button(action: mention) { Label("引用会话、项目或文件", systemImage: "at") }
                        if model.canChoose {
                            Button(action: options) { Label("模型与权限", systemImage: "cpu") }
                        }
                        if model.canCommand {
                            Button(action: commands) { Label("指令", systemImage: "command") }
                        }
                    }
                    .foregroundStyle(Palette.ink)
                    .groupedRow()
                }
            }
            .groupedList()
            .addPickedButton(pick) { dismiss() }
            .modifier(FittedTrayHeight(height: $contentHeight, less: pick.shown ? AddPickedButton.height : 0))
            .toolbar(.hidden, for: .navigationBar)
        }
        // Before iOS 18 there is no measure: what iOS 18 measures for all the rows at the default text size.
        .frame(idealHeight: popover ? contentHeight ?? 385 : nil)
        .inkTint()
        .presentationDetents([contentHeight.map { .height($0) } ?? .medium])
        .presentationDragIndicator(.visible)
        .sheetNotices()
    }
}
