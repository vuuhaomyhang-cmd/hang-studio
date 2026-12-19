import Foundation
import CoreImage
import CoreMedia
import AVFoundation
import Metal
import ImageIO
import UniformTypeIdentifiers

struct RecordingStats: Codable {
    var file: String
    var seconds: Double
    var videoFrames: Int
    var droppedFrames: Int
    var audioFrames: Int64
    var systemAudioFramesIn: Int64
    var micFramesIn: Int64
    var systemPeak: Float
    var micPeak: Float
    var echoCancel: Bool
    var warnings: [String]
}

/// Điều phối mọi nguồn: màn hình, camera, micro → ghép hình → trộn tiếng → ghi file.
final class CaptureEngine: @unchecked Sendable {
    let ciContext: CIContext = {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        if let dev = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: dev, options: [.cacheIntermediates: false, .workingColorSpace: srgb])
        }
        return CIContext(options: [.workingColorSpace: srgb])
    }()

    let screen = ScreenSource()
    let camera = CameraSource()
    let mic = MicSource()
    let mixer = AudioMixer()
    lazy var processor = CameraProcessor(ctx: ciContext)
    lazy var compositor = Compositor(ctx: ciContext)
    private let sysConverter = SystemAudioConverter()
    let sysTap = SystemAudioTap()
    private let tapConverter = SystemAudioConverter()
    /// Tap đã thu được tiếng thật → bỏ tiếng của ScreenCaptureKit (tránh trùng)
    private var tapProven = false
    private let audioQueue = DispatchQueue(label: "hang.mix", qos: .userInitiated)
    private let camLock = NSLock()

    private let lock = NSLock()
    private var _config = CaptureConfig()
    private var _cameraOn = false
    var config: CaptureConfig { lock.withLock { _config } }

    private var _recorder: Recorder?
    private var recorder: Recorder? {
        get { lock.withLock { _recorder } }
        set { lock.withLock { _recorder = newValue } }
    }
    private var mixTimer: DispatchSourceTimer?
    private var recordStartHost: Double = 0
    private var warnings: [String] = []

    var onMicLevel: ((Float) -> Void)?
    var onScreenStopped: ((Error) -> Void)?

    init() {
        camera.onFrame = { [weak self] pb in
            guard let self else { return }
            let cfg = self.config
            guard cfg.camEnabled else { return }
            if let out = self.processor.process(pb, config: cfg) {
                self.compositor.setCamera(out)
            }
        }
        camera.onStop = { [weak self] in self?.compositor.setCamera(nil) }
        screen.onVideo = { [weak self] pb in self?.compositor.setScreen(pb) }
        screen.onAudio = { [weak self] sb in self?.handleSystemAudio(sb) }
        screen.onStopped = { [weak self] err in self?.onScreenStopped?(err) }
        mic.onAudio = { [weak self] p, n, host in
            self?.mixer.write(source: 1, left: p, right: p, count: n, host: host)
        }
        mic.onLevel = { [weak self] v in self?.onMicLevel?(v) }
        sysTap.onAudio = { [weak self] buf, host in
            guard let self else { return }
            if !self.tapProven, let ch = buf.floatChannelData {
                let n = Int(buf.frameLength) * (buf.format.isInterleaved ? Int(buf.format.channelCount) : 1)
                for i in stride(from: 0, to: n, by: 4) where abs(ch[0][i]) > 0.0005 {
                    self.tapProven = true
                    Log.write("tap: đã thu được tiếng máy → dùng tap thay SCK")
                    break
                }
            }
            guard self.tapProven, self.mixer.isActive else { return }
            self.tapConverter.process(buf) { l, r, n in
                self.mixer.write(source: 0, left: l, right: r, count: n, host: host)
            }
        }
    }

    func update(config: CaptureConfig, layout: Layout?) {
        lock.withLock { _config = config }
        if let layout { compositor.update(cfg: config, layout: layout) } else { compositor.update(cfg: config) }
        mixer.gains = (Float(config.systemVolume), Float(config.micVolume))
        if !config.camEnabled { compositor.setCamera(nil) }
    }

    private func handleSystemAudio(_ sb: CMSampleBuffer) {
        guard !tapProven, mixer.isActive, let buf = AudioMixer.pcmBuffer(from: sb) else { return }
        let host = sb.presentationTimeStamp.seconds
        sysConverter.process(buf) { l, r, n in
            mixer.write(source: 0, left: l, right: r, count: n, host: host)
        }
    }

    // MARK: - Nguồn

    func startScreen(displayID: UInt32, layout: Layout, fps: Int) async throws {
        compositor.setScreen(nil)
        try await screen.start(displayID: displayID, layout: layout, fps: fps)
        if !sysTap.running {
            do { try sysTap.start() } catch { Log.write("tap: không chạy được (\(error.localizedDescription)) → dùng tiếng SCK") }
        }
        compositor.start(fps: fps)
    }

    func startCamera(uid: String) {
        processor.reset()
        camera.start(uid: uid)
    }

    func stopCamera() { camera.stop() }

    @discardableResult
    func startMic(uid: String, echoCancel: Bool) -> Bool {
        do {
            try mic.start(uid: uid, echoCancel: echoCancel)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Ghi

    var isRecording: Bool { recorder != nil }

    func addWarning(_ w: String) { audioQueue.async { self.warnings.append(w) } }

    private var parts: [URL] = []
    private var finalURL: URL?
    private var canvasSize: CGSize = .zero

    private func makeRecorder(url: URL) throws -> Recorder {
        let cfg = config
        let rec = try Recorder(url: url, size: canvasSize, fps: cfg.fps, codec: cfg.codec, separateTracks: cfg.separateTracks)
        rec.onSessionStart = { [weak self] pts in
            self?.mixer.begin(t0: pts.seconds)
        }
        rec.onFailed = { [weak self, weak rec] _ in
            guard let self, let rec else { return }
            self.audioQueue.async { self.rollOver(from: rec) }
        }
        return rec
    }

    /// File đang ghi bị hỏng → mở ngay file nối tiếp, quay tiếp không mất hình; lúc dừng sẽ ghép lại
    private func rollOver(from bad: Recorder) {
        guard let cur = recorder, cur === bad, let base = finalURL else { return }
        let n = parts.count + 1
        let url = base.deletingPathExtension().appendingPathExtension("phan\(n).mp4")
        do {
            let rec = try makeRecorder(url: url)
            parts.append(url)
            recorder = rec
            compositor.setRecorder(rec)
            warnings.append("File ghi bị lỗi giữa chừng, đã tự chuyển sang file nối tiếp (phần \(n)).")
            Log.write("recorder: chuyển sang phần \(n)")
        } catch {
            Log.write("recorder: không mở được phần \(n): \(error)")
        }
    }

    func debugRollover() { audioQueue.async { if let r = self.recorder { self.rollOver(from: r) } } }

    func startRecording(url: URL, canvas: CGSize) throws {
        canvasSize = canvas
        finalURL = url
        let first = url.deletingPathExtension().appendingPathExtension("phan1.mp4")
        let rec = try makeRecorder(url: first)
        parts = [first]
        audioQueue.sync { warnings = [] }
        recorder = rec
        recordStartHost = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        compositor.setRecorder(rec)

        let t = DispatchSource.makeTimerSource(queue: audioQueue)
        t.schedule(deadline: .now() + 0.3, repeating: 0.02)
        t.setEventHandler { [weak self] in
            guard let self, let rec = self.recorder else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            if let chunk = self.mixer.mix(upTo: now - 0.25) { rec.appendAudio(chunk) }
        }
        t.resume()
        mixTimer = t
    }

    func stopRecording(_ completion: @escaping (URL?, Error?, RecordingStats?) -> Void) {
        guard let rec = recorder else { completion(nil, nil, nil); return }
        compositor.setRecorder(nil)
        let stopHost = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        // Chờ 0.35 giây để tiếng tới muộn kịp vào, rồi xả hết và đóng file
        audioQueue.asyncAfter(deadline: .now() + 0.35) { [self] in
            mixTimer?.cancel()
            mixTimer = nil
            let endHost = rec.endTime?.seconds ?? stopHost
            if let chunk = mixer.mix(upTo: endHost) { rec.appendAudio(chunk) }
            let stats = RecordingStats(file: (self.finalURL ?? rec.url).lastPathComponent,
                                       seconds: stopHost - recordStartHost,
                                       videoFrames: rec.videoFrames, droppedFrames: rec.droppedFrames,
                                       audioFrames: rec.audioFrames,
                                       systemAudioFramesIn: mixer.framesIn[0], micFramesIn: mixer.framesIn[1],
                                       systemPeak: mixer.peaks[0], micPeak: mixer.peaks[1],
                                       echoCancel: mic.echoCancelActive, warnings: warnings)
            mixer.end()
            recorder = nil
            let parts = self.parts, final = self.finalURL ?? rec.url
            rec.finish { err in
                Self.assemble(parts: parts, into: final) { url, mergeErr in
                    completion(url, url == nil ? (mergeErr ?? err) : nil, stats)
                }
            }
        }
    }

    /// 1 phần → đổi tên; nhiều phần → ghép (không nén lại). Phần hỏng vẫn đọc được tới đoạn 10 giây cuối cùng.
    static func assemble(parts: [URL], into final: URL, _ done: @escaping (URL?, Error?) -> Void) {
        let fm = FileManager.default
        let usable = parts.filter { u in
            let a = AVURLAsset(url: u)
            return fm.fileExists(atPath: u.path) && CMTimeGetSeconds(a.duration) > 0.2
        }
        if usable.isEmpty { done(nil, nil); return }
        if usable.count == 1 {
            do {
                try? fm.removeItem(at: final)
                try fm.moveItem(at: usable[0], to: final)
                parts.filter { $0 != usable[0] }.forEach { try? fm.removeItem(at: $0) }
                done(final, nil)
            } catch { done(usable[0], nil) }
            return
        }
        let comp = AVMutableComposition()
        var cursor = CMTime.zero
        for u in usable {
            let a = AVURLAsset(url: u)
            let range = CMTimeRange(start: .zero, duration: a.duration)
            try? comp.insertTimeRange(range, of: a, at: cursor)
            cursor = CMTimeAdd(cursor, a.duration)
        }
        guard let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            done(usable[0], nil); return
        }
        try? fm.removeItem(at: final)
        ex.outputURL = final
        ex.outputFileType = .mp4
        ex.exportAsynchronously {
            Log.write("recorder: ghép \(usable.count) phần status=\(ex.status.rawValue) error=\(String(describing: ex.error))")
            if ex.status == .completed {
                parts.forEach { try? fm.removeItem(at: $0) }
                done(final, nil)
            } else {
                done(usable[0], ex.error)   // giữ nguyên các phần để không mất gì
            }
        }
    }

    // MARK: - Chụp

    func snapshot(to url: URL) -> Bool {
        guard let pb = compositor.lastFrame else { return false }
        let img = CIImage(cvPixelBuffer: pb)
        guard let cg = ciContext.createCGImage(img, from: img.extent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest)
    }
}
