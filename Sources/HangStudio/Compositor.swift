import Foundation
import CoreImage
import CoreVideo
import CoreMedia
import CoreGraphics

/// Ghép từng khung hình: màn hình + webcam (đã xử lý) → 1 khung duy nhất,
/// dùng chung cho bản xem trước, ảnh chụp và file ghi. Nhờ vậy xem trước khớp 100% với video.
final class Compositor: @unchecked Sendable {
    private let ctx: CIContext
    let queue = DispatchQueue(label: "hang.compositor", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    private var screenPB: CVPixelBuffer?
    private var camPB: CVPixelBuffer?
    private var cfg = CaptureConfig()
    private var layout = Layout.placeholder
    private var _previewEnabled = true
    private var _lastFrame: CVPixelBuffer?

    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var maskKey = ""
    private var maskImage: CIImage?

    /// Chỉ truy cập trên `queue`
    private var recorder: Recorder?

    var previewSink: ((CVPixelBuffer) -> Void)?
    private(set) var ticks = 0

    init(ctx: CIContext) { self.ctx = ctx }

    func setScreen(_ pb: CVPixelBuffer?) { lock.withLock { screenPB = pb } }
    func setCamera(_ pb: CVPixelBuffer?) { lock.withLock { camPB = pb } }
    func update(cfg: CaptureConfig, layout: Layout) { lock.withLock { self.cfg = cfg; self.layout = layout } }
    func update(cfg: CaptureConfig) { lock.withLock { self.cfg = cfg } }
    var previewEnabled: Bool {
        get { lock.withLock { _previewEnabled } }
        set { lock.withLock { _previewEnabled = newValue } }
    }
    var lastFrame: CVPixelBuffer? { lock.withLock { _lastFrame } }

    func setRecorder(_ r: Recorder?) { queue.sync { recorder = r } }

    func start(fps: Int) {
        stop()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let interval = 1.0 / Double(fps)
        t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        let (screen, cam, cfg, layout, preview) = lock.withLock { (screenPB, camPB, self.cfg, self.layout, _previewEnabled) }
        // Không cần làm gì nếu không ai xem và không ghi
        if !preview && recorder == nil { return }

        if pool == nil || poolSize != layout.canvas {
            pool = Compositor.makePool(layout.canvas)
            poolSize = layout.canvas
        }
        guard let pool else { return }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out)
        guard let out else { return }
        CVBufferSetAttachment(out, kCVImageBufferCGColorSpaceKey, srgb, .shouldPropagate)

        let img = compose(screen: screen, cam: cam, cfg: cfg, layout: layout)
        ctx.render(img, to: out, bounds: CGRect(origin: .zero, size: layout.canvas), colorSpace: srgb)

        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        // Canvas đổi giữa chừng → bỏ qua ghi (kích thước adaptor cố định), tránh làm hỏng file
        if let r = recorder, r.size == layout.canvas { r.appendVideo(out, pts: pts) }
        lock.withLock { _lastFrame = out }
        ticks += 1
        if preview { previewSink?(out) }
    }

    func compose(screen: CVPixelBuffer?, cam: CVPixelBuffer?, cfg: CaptureConfig, layout: Layout) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: layout.canvas)
        var out = CIImage(color: .black).cropped(to: canvasRect)

        if let screen {
            let si = CIImage(cvPixelBuffer: screen)
            let r = layout.toCI(layout.screenRect)
            let sx = r.width / si.extent.width, sy = r.height / si.extent.height
            let placed = si.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .transformed(by: CGAffineTransform(translationX: r.minX, y: r.minY))
            out = placed.composited(over: out)
        }

        if cfg.camEnabled, let cam {
            var ci = CIImage(cvPixelBuffer: cam)
            if cfg.camMirror {
                ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -ci.extent.width, y: 0))
            }
            let target = layout.toCI(layout.camRect(cfg))
            // Cắt giữa ảnh webcam theo tỉ lệ khung
            let e = ci.extent
            let ta = target.width / target.height
            var crop = e
            if e.width / e.height > ta {
                crop.size.width = e.height * ta
                crop.origin.x = e.midX - crop.width / 2
            } else {
                crop.size.height = e.width / ta
                crop.origin.y = e.midY - crop.height / 2
            }
            let s = target.width / crop.width
            ci = ci.cropped(to: crop)
                .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                .transformed(by: CGAffineTransform(scaleX: s, y: s))
            if cfg.bgMode != .remove {
                let mask = shapeMask(size: target.size, shape: cfg.camShape)
                ci = ci.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: CIImage.clear.cropped(to: CGRect(origin: .zero, size: target.size)),
                    kCIInputMaskImageKey: mask,
                ])
            }
            ci = ci.transformed(by: CGAffineTransform(translationX: target.minX, y: target.minY))
            out = ci.composited(over: out)
        }
        return out.cropped(to: canvasRect)
    }

    private func shapeMask(size: CGSize, shape: CamShape) -> CIImage {
        let w = max(1, Int(size.width.rounded(.up))), h = max(1, Int(size.height.rounded(.up)))
        let key = "\(w)x\(h)-\(shape.rawValue)"
        lock.lock(); defer { lock.unlock() }
        if key == maskKey, let m = maskImage { return m }
        let cs = CGColorSpaceCreateDeviceGray()
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return CIImage.white }
        c.setFillColor(gray: 0, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        c.setFillColor(gray: 1, alpha: 1)
        c.setShouldAntialias(true)
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        if shape == .circle {
            c.fillEllipse(in: rect)
        } else {
            let r = min(Double(w), Double(h)) * 0.12
            c.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
            c.fillPath()
        }
        let img = c.makeImage().map { CIImage(cgImage: $0) } ?? CIImage.white
        maskKey = key
        maskImage = img
        return img
    }

    static func makePool(_ size: CGSize) -> CVPixelBufferPool? {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey as String: 6] as CFDictionary,
                                attrs as CFDictionary, &pool)
        return pool
    }
}
