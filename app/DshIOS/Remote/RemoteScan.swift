import AVFoundation
import SwiftUI

/// Reads the code Agents Anywhere shows on a computer and does what it is for: signs in to the
/// account it carries, or connects that computer at its own address.
struct RemoteScanSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var step = Step.scanning
    @State private var failure: String?
    @State private var cameraDenied = false
    /// The system keeps the camera from the app: without a word the preview is only a black box.
    @State private var cameraBusy = false
    @State private var shared: RemoteShareInvite?

    #if DEBUG
    /// The simulator has no camera: `-dshRemoteScan <text>` stands for a code held up to it. Not
    /// read through UserDefaults, which takes the JSON of a sign-in code for a dictionary.
    static let held: String? = {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.firstIndex(of: "-dshRemoteScan").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }()
    #endif

    private enum Step: Hashable {
        case scanning
        case login(RemoteLoginCode)
        case direct(RemoteDirectCode)
        /// Its one-time word was used up or absent: paired with the code both screens show.
        case pairing(RemoteDirectComputer, RemoteEndpoint)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                switch step {
                case .scanning: scanner
                case .login(let code):
                    waiting("请在电脑上确认登录", detail: "电脑上会显示这台设备的登录请求，点确认后这里自动完成。", about: [code.account, code.server.host ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                case .direct(let code):
                    waiting("正在连接电脑…", detail: "手机要和电脑在同一个网络里，或者在同一个 Tailscale 里。", about: code.name ?? "")
                case .pairing(let computer, let endpoint):
                    RemotePairingView(target: .direct(computer, endpoint)) { dismiss() }
                }
                if let failure {
                    Text(failure).font(.footnote).foregroundStyle(Palette.removed).multilineTextAlignment(.center).padding(.horizontal, 28)
                }
            }
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.background)
            .navigationTitle("扫码连接")
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
        }
        .inkTint()
        .sheet(item: $shared, onDismiss: { dismiss() }) { RemoteShareAcceptSheet(invite: $0) }
        .task {
            #if DEBUG
            if let text = Self.held { read(text); return }
            #endif
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .denied, .restricted: cameraDenied = true
            case .notDetermined: cameraDenied = !(await AVCaptureDevice.requestAccess(for: .video))
            default: break
            }
        }
        // The request and the wait belong to the scanned code: closing the sheet ends them.
        .task(id: step) { await carryOut(step) }
    }

    @ViewBuilder
    private var scanner: some View {
        if cameraDenied {
            ContentUnavailableView {
                Label("需要相机权限", systemImage: "camera")
            } description: {
                Text("扫描电脑上的二维码要用到相机。")
            } actions: {
                Button("打开系统设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        } else {
            RemoteCodeScanner(busy: $cameraBusy, found: read)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay(alignment: .bottom) {
                    if !cameraBusy {
                        Text("对准电脑上的二维码").font(.footnote.weight(.medium)).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(.bottom, 16)
                    }
                }
                .overlay {
                    if cameraBusy {
                        ContentUnavailableView {
                            Label("相机暂时用不了", systemImage: "camera")
                        } description: {
                            Text("系统认为还有别的 App 在前台，没有把相机交给 Fish Pocket。退出分屏、关掉其他 App 再试；还是不行，重启设备通常就能恢复。")
                        }
                        // On the preview's black, in either appearance.
                        .environment(\.colorScheme, .dark)
                    }
                }
                .padding(.horizontal, 20)
            Text("在电脑上打开 Agents Anywhere，点侧边栏的「手机连接」。登录二维码和局域网直连的二维码都可以扫。")
                .font(.footnote)
                .foregroundStyle(Palette.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
    }

    private func read(_ text: String) {
        guard step == .scanning else { return }
        switch RemoteLoginCode.read(text) {
        case .login(let code)?:
            Haptics.success()
            failure = nil
            step = .login(code)
        case .outdated?:
            failure = String(localized: "这是 Agents Anywhere 2 的二维码。请先把电脑上的 Agents Anywhere 升级到 3.0，再扫新的二维码。")
        case nil:
            if text.contains("://"), let invite = RemoteShareInvite(text) {
                Haptics.success()
                failure = nil
                shared = invite
                return
            }
            guard let code = RemoteDirectCode(scanned: text) else {
                failure = String(localized: "这不是 Agents Anywhere 的二维码。")
                return
            }
            Haptics.success()
            failure = nil
            step = .direct(code)
        }
    }

    private func carryOut(_ step: Step) async {
        do {
            switch step {
            case .scanning, .pairing: return
            case .login(let code):
                try await app.remote.signIn(code)
            case .direct(let code):
                if let next = try await app.remote.connect(code) {
                    guard !Task.isCancelled else { return }
                    self.step = .pairing(next.computer, next.endpoint)
                    return
                }
            }
            // Built anew meanwhile, the page that took over from this one carries on.
            guard !Task.isCancelled else { return }
            if case .login = step { RemoteStats.record("signin", ["way": "scan"]) } else { RemoteStats.record("pair", ["way": "scan"]) }
            Haptics.success()
            dismiss()
        } catch {
            let problem = RemoteError(error)
            guard problem.kind != .cancelled, !Task.isCancelled else { return }
            if case .login = step { RemoteStats.ended("signin", error, ["way": "scan"]) } else { RemoteStats.ended("pair", error, ["way": "scan"]) }
            Haptics.error()
            failure = problem.message
            self.step = .scanning
        }
    }

    private func waiting(_ title: LocalizedStringKey, detail: LocalizedStringKey, about: String) -> some View {
        VStack(spacing: 14) {
            Spacer()
            ProgressView().controlSize(.large)
            Text(title).font(.title3.weight(.semibold))
            if !about.isEmpty { Text(about).font(.footnote).foregroundStyle(Palette.secondary) }
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(Palette.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
            Button("重新扫描") { step = .scanning }.buttonStyle(.capsule(.outline, height: 44, fill: false))
        }
    }
}

/// The camera, reporting each QR code it reads, and whether the system is keeping it from the app.
struct RemoteCodeScanner: UIViewRepresentable {
    @Binding var busy: Bool
    let found: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(busy: $busy, found: found) }

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.backgroundColor = .black
        let session = AVCaptureSession()
        context.coordinator.session = session
        context.coordinator.watchInterruptions(of: session)
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return view }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return view }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(context.coordinator, queue: .main)
        output.metadataObjectTypes = [.qr]
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        return view
    }

    func updateUIView(_ view: Preview, context: Context) { context.coordinator.found = found }

    static func dismantleUIView(_ view: Preview, coordinator: Coordinator) {
        coordinator.stopWatching()
        let session = coordinator.session
        DispatchQueue.global(qos: .userInitiated).async { session?.stopRunning() }
    }

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        var found: (String) -> Void
        var session: AVCaptureSession?
        private let busy: Binding<Bool>
        private var observers: [NSObjectProtocol] = []
        private var last = ""
        private var lastAt = Date.distantPast

        init(busy: Binding<Bool>, found: @escaping (String) -> Void) {
            self.busy = busy
            self.found = found
        }

        /// iOS gives no error when it refuses the camera, only an interruption: another app in front
        /// beside this one (split view, or iOS wrongly taking the Camera app for open, seen on 27.3
        /// until a restart) or one using the camera. The session goes on by itself once it ends.
        func watchInterruptions(of session: AVCaptureSession) {
            let center = NotificationCenter.default
            let busy = busy
            observers = [
                center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { note in
                    let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int).flatMap(AVCaptureSession.InterruptionReason.init)
                    // Leaving the app stops the camera too: nothing to explain, it is back on return.
                    busy.wrappedValue = reason != .videoDeviceNotAvailableInBackground
                },
                center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { _ in
                    busy.wrappedValue = false
                },
            ]
        }

        func stopWatching() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            // The same code is read many times a second: report it once every two seconds.
            if text == last, Date().timeIntervalSince(lastAt) < 2 { return }
            last = text
            lastAt = Date()
            found(text)
        }
    }
}
