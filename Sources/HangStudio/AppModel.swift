import Foundation
import SwiftUI
import AVFoundation
import AppKit
import CoreGraphics

struct PermissionState: Equatable {
    var screen = false
    var camera: AVAuthorizationStatus = .notDetermined
    var mic: AVAuthorizationStatus = .notDetermined
    var allGood: Bool { screen && camera == .authorized && mic == .authorized }
}

struct Banner: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var isWarning: Bool
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let engine = CaptureEngine()

    @Published var config: CaptureConfig {
        didSet { configChanged(old: oldValue) }
    }
    @Published var displays: [DisplayInfo] = []
    @Published var cameras: [DeviceInfo] = []
    @Published var mics: [DeviceInfo] = []
    @Published var layout: Layout = .placeholder
    @Published var perms = PermissionState()

    @Published var isRecording = false
    @Published var isFinishing = false
    @Published var countdown: Int?
    @Published var elapsed: TimeInterval = 0
    @Published var micLevel: Float = 0
    @Published var banner: Banner?
    @Published var echoCancelActive = false

    @Published var showSettings = true
    @Published var showLibrary = false
    @Published var showPermissions = false
    @Published var lastSaved: URL?
    @Published var screenRunning = false

    weak var previewView: PreviewNSView?
    private var mini: MiniPreviewWindow?
    private var mainVisible = true
    @Published var miniEnabled = true   // tự hiện xem trước nhỏ khi chuyển sang cửa sổ khác
    private var recordStart = Date()
    private var tickTimer: Timer?
    private var countdownTask: Task<Void, Never>?
    private var countdownWindow: CountdownWindow?
    private var micWatchdog: Timer?
    private var levelPending = false
    private var previewPending = false
    private var bannerTask: Task<Void, Never>?
    private var started = false
    private var screenRestartTask: Task<Void, Never>?

    private init() {
        config = CaptureConfig.load()
    }

    // MARK: - Khởi động

    func launch() {
        guard !started else { return }
        started = true
        refreshDevices()
        if config.displayID == 0 || !displays.contains(where: { $0.id == config.displayID }) {
            config.displayID = displays.first?.id ?? CGMainDisplayID()
        }
        refreshPerms()
        observeDevices()

        engine.onMicLevel = { [weak self] v in
            guard let self else { return }
            Task { @MainActor in
                guard !self.levelPending else { return }
                self.levelPending = true
                try? await Task.sleep(nanoseconds: 60_000_000)
                self.micLevel = v
                self.levelPending = false
            }
        }
        engine.onScreenStopped = { [weak self] err in
            Task { @MainActor in
                self?.screenRunning = false
                self?.showBanner("Luồng quay màn hình bị dừng: \(err.localizedDescription)", warning: true)
            }
        }
        engine.compositor.previewSink = { [weak self] pb in
            guard let self else { return }
            DispatchQueue.main.async {
                if self.mainVisible { self.previewView?.show(pb) }
                if let m = self.mini, m.isVisible { m.preview.show(pb) }
            }
        }

        updateLayout()
        engine.update(config: config, layout: layout)
        startSources()

        if !perms.allGood { showPermissions = true }

        if let i = CommandLine.arguments.firstIndex(of: "--selftest"),
           i + 1 < CommandLine.arguments.count, let secs = Double(CommandLine.arguments[i + 1]) {
            runSelfTest(seconds: secs)
        }
    }

    func startSources() {
        if perms.screen { restartScreen() }
        if perms.camera == .authorized && config.camEnabled { engine.startCamera(uid: config.cameraUID) }
        if perms.mic == .authorized { restartMic() }
    }

    // MARK: - Quyền

    func refreshPerms() {
        perms = PermissionState(screen: CGPreflightScreenCaptureAccess(),
                                camera: AVCaptureDevice.authorizationStatus(for: .video),
                                mic: AVCaptureDevice.authorizationStatus(for: .audio))
    }

    func requestScreen() {
        if !CGRequestScreenCaptureAccess() {
            openSettings("Privacy_ScreenCapture")
        }
        refreshPerms()
    }

    func requestCamera() {
        if perms.camera == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { _ in
                Task { @MainActor in
                    self.refreshPerms()
                    if self.perms.camera == .authorized { self.refreshDevices(); self.engine.startCamera(uid: self.config.cameraUID) }
                }
            }
        } else { openSettings("Privacy_Camera") }
    }

    func requestMic() {
        if perms.mic == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor in
                    self.refreshPerms()
                    if self.perms.mic == .authorized { self.refreshDevices(); self.restartMic() }
                }
            }
        } else { openSettings("Privacy_Microphone") }
    }

    func openSettings(_ anchor: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(u)
        }
    }

    func relaunch() {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        let url = Bundle.main.bundleURL
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: - Thiết bị

    func refreshDevices() {
        displays = Devices.displays()
        cameras = Devices.cameras()
        mics = Devices.microphones()
        if !cameras.contains(where: { $0.id == config.cameraUID }), let f = cameras.first {
            config.cameraUID = f.id
        }
        if !mics.contains(where: { $0.id == config.micUID }) {
            let preferred = mics.first(where: { $0.isBuiltIn }) ?? mics.first
            if let p = preferred { config.micUID = p.id }
        }
    }

    private func observeDevices() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshDevices() }
        }
        nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] n in
            let uid = (n.object as? AVCaptureDevice)?.uniqueID
            let isAudio = (n.object as? AVCaptureDevice)?.hasMediaType(.audio) ?? false
            Task { @MainActor in self?.deviceDisconnected(uid: uid, isAudio: isAudio) }
        }
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.displays = Devices.displays()
                if !self.isRecording { self.updateLayout(); self.restartScreen() }
            }
        }
        engine.mic.onConfigChange = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // Chờ macOS dựng xong danh sách thiết bị (cắm/tháo AirPods) rồi mới mở lại micro
                try? await Task.sleep(nanoseconds: 800_000_000)
                self.restartMic()
            }
        }
    }

    private func deviceDisconnected(uid: String?, isAudio: Bool) {
        let wasMic = uid == config.micUID
        let wasCam = uid == config.cameraUID
        refreshDevices()
        if wasMic {
            if let builtIn = mics.first(where: { $0.isBuiltIn }) ?? mics.first {
                config.micUID = builtIn.id
                let msg = "Micro vừa bị ngắt kết nối. Đã tự chuyển sang “\(builtIn.name)”\(isRecording ? ", video vẫn đang quay." : ".")"
                showBanner(msg, warning: true)
                engine.addWarning(msg)
            } else {
                showBanner("Micro vừa bị ngắt kết nối và không còn micro nào khác.", warning: true)
            }
        }
        if wasCam {
            showBanner("Camera vừa bị ngắt kết nối.", warning: true)
            if let c = cameras.first { config.cameraUID = c.id }
        }
    }

    var selectedMicIsBluetooth: Bool { mics.first(where: { $0.id == config.micUID })?.isBluetooth ?? false }

    // MARK: - Cài đặt thay đổi

    private func configChanged(old: CaptureConfig) {
        config.save()
        let screenChanged = old.screenKey() != config.screenKey()
        if screenChanged { updateLayout() }
        engine.update(config: config, layout: screenChanged ? layout : nil)

        if screenChanged && !isRecording && perms.screen {
            restartScreen()
        }
        if (old.cameraUID != config.cameraUID || old.camEnabled != config.camEnabled) && perms.camera == .authorized {
            if config.camEnabled { engine.startCamera(uid: config.cameraUID) } else { engine.stopCamera() }
        }
        if (old.micUID != config.micUID || old.echoCancel != config.echoCancel) && perms.mic == .authorized {
            restartMic()
            if old.micUID != config.micUID && selectedMicIsBluetooth {
                showBanner("Mic Bluetooth sẽ làm giảm chất lượng âm thanh. Nên dùng mic có dây hoặc mic của máy.", warning: true)
            }
        }
    }

    func updateLayout() {
        let d = displays.first(where: { $0.id == config.displayID }) ?? displays.first
        let size = d?.size ?? CGSize(width: 1512, height: 982)
        layout = Layout.make(cfg: config, displaySize: size, menuBar: d?.menuBar ?? 0)
    }

    func restartScreen() {
        screenRestartTask?.cancel()
        let cfg = config, lay = layout
        engine.compositor.update(cfg: cfg, layout: lay)
        screenRestartTask = Task {
            do {
                try await engine.startScreen(displayID: cfg.displayID, layout: lay, fps: cfg.fps)
                screenRunning = true
            } catch {
                screenRunning = false
                refreshPerms()
                if perms.screen {
                    showBanner("Không quay được màn hình: \(error.localizedDescription)", warning: true)
                }
            }
        }
    }

    private var micRetry = 0

    func restartMic() {
        guard perms.mic == .authorized else { return }
        let ok = engine.startMic(uid: config.micUID, echoCancel: config.echoCancel)
        echoCancelActive = engine.mic.echoCancelActive
        if ok { micRetry = 0 }
        if !ok {
            Log.write("restartMic thất bại uid=\(config.micUID) lần \(micRetry + 1)")
            if micRetry < 6 {
                // Thiết bị âm thanh đang đổi → thử lại sau 1 giây
                micRetry += 1
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    self.refreshDevices()
                    self.restartMic()
                }
                return
            }
            micRetry = 0
            showBanner("Không mở được micro đã chọn.", warning: true)
        } else if config.echoCancel && !echoCancelActive {
            micRetry = 0
            showBanner("Lọc tiếng vọng chỉ chạy với micro mặc định của máy. Với micro này, nên đeo tai nghe khi quay.", warning: true)
        }
    }

    // MARK: - Xem trước nhỏ

    func setMainVisible(_ visible: Bool) {
        mainVisible = visible
        if visible { mini?.hide() }
        else if miniEnabled && perms.screen { showMini() }
        updatePreviewEnabled()
    }

    func showMini() {
        if mini == nil {
            let m = MiniPreviewWindow(model: self)
            m.onClose = { [weak self] in
                Task { @MainActor in self?.updatePreviewEnabled() }
            }
            mini = m
        }
        mini?.panel.contentAspectRatio = layout.canvas
        mini?.show()
        updatePreviewEnabled()
    }

    func toggleMini() {
        if let m = mini, m.isVisible { m.hide(); updatePreviewEnabled() } else { showMini() }
    }

    private func updatePreviewEnabled() {
        engine.compositor.previewEnabled = mainVisible || (mini?.isVisible ?? false)
    }

    // MARK: - Webcam

    func moveCam(x: Double, y: Double) {
        let r = layout.camRect(config)
        let maxX = 1 - Double(r.width / layout.canvas.width)
        let maxY = 1 - Double(r.height / layout.canvas.height)
        config.camX = min(max(0, x), maxX)
        config.camY = min(max(0, y), maxY)
    }

    func resizeCam(width: Double) {
        config.camW = min(max(0.08, width), 0.6)
        moveCam(x: config.camX, y: config.camY)
    }

    // MARK: - Quay

    func toggleRecording() {
        if isRecording { stopRecording() }
        else if countdown != nil { cancelCountdown() }
        else if !isFinishing { startCountdown() }
    }

    func startCountdown() {
        guard perms.screen else { showPermissions = true; return }
        let win = CountdownWindow(displayID: config.displayID)
        countdownWindow = win
        countdownTask = Task {
            for n in stride(from: 3, through: 1, by: -1) {
                countdown = n
                win.show(n)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
            }
            win.close()
            countdownWindow = nil
            let cancelled = Task.isCancelled
            countdown = nil
            if !cancelled { beginRecording() }
        }
    }

    func cancelCountdown() {
        countdownTask?.cancel()
        countdownWindow?.close()
        countdownWindow = nil
        countdown = nil
    }

    func beginRecording() {
        if !screenRunning { restartScreen() }
        do {
            try engine.startRecording(url: Storage.newVideoURL(), canvas: layout.canvas)
            isRecording = true
            recordStart = Date()
            elapsed = 0
            tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.elapsed = Date().timeIntervalSince(self.recordStart)
                }
            }
            startMicWatchdog()
        } catch {
            showBanner("Không bắt đầu quay được: \(error.localizedDescription)", warning: true)
        }
    }

    func stopRecording(_ done: ((RecordingStats?) -> Void)? = nil) {
        guard isRecording else { return }
        isRecording = false
        isFinishing = true
        tickTimer?.invalidate(); tickTimer = nil
        micWatchdog?.invalidate(); micWatchdog = nil
        engine.stopRecording { url, err, stats in
            Task { @MainActor in
                self.isFinishing = false
                if let url {
                    self.lastSaved = url
                    self.showBanner("Đã lưu video: \(url.lastPathComponent)", warning: false)
                } else {
                    self.showBanner("Lưu video bị lỗi: \(err?.localizedDescription ?? "không rõ")", warning: true)
                }
                done?(stats)
            }
        }
    }

    private func startMicWatchdog() {
        var warned = false
        var staleSince: Double = 0
        micWatchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording else { return }
                let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                let stale = now - self.engine.mic.lastBufferHost > 2
                if stale {
                    if !warned {
                        warned = true
                        staleSince = now
                        let msg = "Mất tín hiệu micro. Đang thử kết nối lại, video vẫn tiếp tục quay."
                        self.showBanner(msg, warning: true)
                        self.engine.addWarning(msg)
                        Log.write("watchdog: micro im lặng → mở lại")
                        self.refreshDevices()
                        if !self.mics.contains(where: { $0.id == self.config.micUID }),
                           let b = self.mics.first(where: { $0.isBuiltIn }) {
                            self.config.micUID = b.id
                        } else {
                            self.restartMic()
                        }
                    } else if now - staleSince > 3 {
                        // Vẫn chưa có tiếng → thử lại mỗi 3 giây
                        staleSince = now
                        Log.write("watchdog: vẫn im lặng → thử lại")
                        self.refreshDevices()
                        self.restartMic()
                    }
                } else if warned {
                    warned = false
                    self.showBanner("Micro đã có tín hiệu trở lại.", warning: false)
                    Log.write("watchdog: micro có lại tín hiệu")
                }
            }
        }
    }

    func snapshot() {
        let url = Storage.newSnapshotURL()
        if engine.snapshot(to: url) {
            showBanner("Đã lưu ảnh chụp: \(url.lastPathComponent)", warning: false)
        } else {
            showBanner("Chưa có hình để chụp.", warning: true)
        }
    }

    func showBanner(_ text: String, warning: Bool) {
        banner = Banner(text: text, isWarning: warning)
        bannerTask?.cancel()
        bannerTask = Task {
            try? await Task.sleep(nanoseconds: warning ? 8_000_000_000 : 4_000_000_000)
            if !Task.isCancelled { banner = nil }
        }
    }

    var elapsedText: String {
        let s = Int(elapsed)
        return String(format: "%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }

    // MARK: - Tự kiểm tra (chạy bằng tham số --selftest <giây>)

    private func runSelfTest(seconds: Double) {
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard perms.screen else {
                writeSelfTest(["error": "missing screen permission"])
                NSApp.terminate(nil)
                return
            }
            beginRecording()
            if CommandLine.arguments.contains("--rollover") {
                // Giả lập file hỏng giữa chừng để thử tự chuyển file + ghép
                try? await Task.sleep(nanoseconds: UInt64(seconds * 0.5 * 1_000_000_000))
                engine.debugRollover()
                try? await Task.sleep(nanoseconds: UInt64(seconds * 0.5 * 1_000_000_000))
            } else {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
            stopRecording { stats in
                if let stats, let d = try? JSONEncoder().encode(stats) {
                    try? d.write(to: Storage.folder.appendingPathComponent("selftest.json"))
                } else {
                    self.writeSelfTest(["error": "no stats"])
                }
                NSApp.terminate(nil)
            }
        }
    }

    private func writeSelfTest(_ dict: [String: String]) {
        if let d = try? JSONEncoder().encode(dict) {
            try? d.write(to: Storage.folder.appendingPathComponent("selftest.json"))
        }
    }
}
