import Foundation
import CoreGraphics

enum BackgroundMode: String, CaseIterable, Identifiable, Codable {
    case none, blur, remove
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "Giữ nguyên"
        case .blur: return "Làm mờ nền"
        case .remove: return "Xoá phông"
        }
    }
}

enum BeautyPreset: String, CaseIterable, Identifiable, Codable {
    case off, natural, bright, rosy
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Tắt"
        case .natural: return "Tự nhiên"
        case .bright: return "Sáng trong"
        case .rosy: return "Hồng hào"
        }
    }
}

enum CamShape: String, CaseIterable, Identifiable, Codable {
    case circle, rounded
    var id: String { rawValue }
    var label: String { self == .circle ? "Tròn" : "Chữ nhật" }
}

enum AspectMode: String, CaseIterable, Identifiable, Codable {
    case native, letterbox169, crop169
    var id: String { rawValue }
    var label: String {
        switch self {
        case .native: return "Gốc màn hình"
        case .letterbox169: return "16:9 viền đen"
        case .crop169: return "16:9 cắt mép"
        }
    }
}

enum Quality: String, CaseIterable, Identifiable, Codable {
    case p1080, k4
    var id: String { rawValue }
    var label: String { self == .p1080 ? "1080p" : "4K" }
    var longSide: CGFloat { self == .p1080 ? 1920 : 3840 }
}

enum VideoCodec: String, CaseIterable, Identifiable, Codable {
    case h264, hevc
    var id: String { rawValue }
    var label: String { self == .h264 ? "H.264" : "HEVC (nhẹ hơn)" }
}

/// Toàn bộ cài đặt. Được đọc bởi các luồng quay (qua bản sao có khoá).
struct CaptureConfig: Codable, Equatable {
    var displayID: UInt32 = 0
    var aspect: AspectMode = .native
    var hideMenuBar: Bool = false
    var quality: Quality = .p1080
    var fps: Int = 30
    var codec: VideoCodec = .h264

    var cameraUID: String = ""
    var camEnabled: Bool = true
    var camMirror: Bool = true
    var camShape: CamShape = .circle
    /// Góc trên-trái và chiều rộng, tính theo tỉ lệ khung hình (0...1)
    var camX: Double = 0.77
    var camY: Double = 0.60
    var camW: Double = 0.20
    var bgMode: BackgroundMode = .none
    var blurAmount: Double = 0.6
    var beauty: BeautyPreset = .natural
    var beautyIntensity: Double = 0.7

    var micUID: String = ""
    var systemVolume: Double = 1.0
    var micVolume: Double = 1.0
    var separateTracks: Bool = false
    var echoCancel: Bool = true

    static let defaultsKey = "HangStudio.config.v1"

    static func load() -> CaptureConfig {
        if let d = UserDefaults.standard.data(forKey: defaultsKey),
           let c = try? JSONDecoder().decode(CaptureConfig.self, from: d) {
            return c
        }
        return CaptureConfig()
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(d, forKey: CaptureConfig.defaultsKey)
        }
    }

    /// Các trường mà khi đổi phải khởi động lại luồng quay màn hình
    func screenKey() -> String {
        "\(displayID)|\(aspect.rawValue)|\(hideMenuBar)|\(quality.rawValue)|\(fps)"
    }
}

/// Bố cục khung hình: kích thước canvas, vùng màn hình, vùng cắt nguồn.
struct Layout: Equatable {
    var canvas: CGSize
    /// Vùng màn hình trong canvas (gốc trên-trái, pixel)
    var screenRect: CGRect
    /// Vùng lấy từ màn hình (điểm, gốc trên-trái của màn hình)
    var sourceRect: CGRect
    var capturePixelSize: CGSize

    static let placeholder = Layout(canvas: CGSize(width: 1920, height: 1200),
                                    screenRect: CGRect(x: 0, y: 0, width: 1920, height: 1200),
                                    sourceRect: CGRect(x: 0, y: 0, width: 1512, height: 945),
                                    capturePixelSize: CGSize(width: 1920, height: 1200))

    private static func even(_ v: CGFloat) -> CGFloat { CGFloat(Int(v.rounded()) / 2 * 2) }

    static func make(cfg: CaptureConfig, displaySize: CGSize, menuBar: CGFloat) -> Layout {
        var src = CGRect(origin: .zero, size: displaySize)
        if cfg.hideMenuBar && menuBar > 0 {
            src.origin.y = menuBar
            src.size.height -= menuBar
        }
        let long = cfg.quality.longSide
        var canvas: CGSize
        var screenRect: CGRect
        switch cfg.aspect {
        case .native:
            let a = src.width / max(src.height, 1)
            canvas = a >= 1 ? CGSize(width: long, height: even(long / a))
                            : CGSize(width: even(long * a), height: long)
            screenRect = CGRect(origin: .zero, size: canvas)
        case .crop169:
            let a: CGFloat = 16.0 / 9.0
            if src.width / src.height > a {
                let w = src.height * a
                src.origin.x += (src.width - w) / 2
                src.size.width = w
            } else {
                let h = src.width / a
                src.origin.y += (src.height - h) / 2
                src.size.height = h
            }
            canvas = CGSize(width: long, height: even(long * 9 / 16))
            screenRect = CGRect(origin: .zero, size: canvas)
        case .letterbox169:
            canvas = CGSize(width: long, height: even(long * 9 / 16))
            let a = src.width / src.height
            let ca = canvas.width / canvas.height
            if a > ca {
                let h = even(canvas.width / a)
                screenRect = CGRect(x: 0, y: (canvas.height - h) / 2, width: canvas.width, height: h)
            } else {
                let w = even(canvas.height * a)
                screenRect = CGRect(x: (canvas.width - w) / 2, y: 0, width: w, height: canvas.height)
            }
        }
        return Layout(canvas: canvas, screenRect: screenRect, sourceRect: src,
                      capturePixelSize: CGSize(width: even(screenRect.width), height: even(screenRect.height)))
    }

    /// Khung webcam trong canvas (pixel, gốc trên-trái)
    func camRect(_ cfg: CaptureConfig) -> CGRect {
        let w = max(80, CGFloat(cfg.camW) * canvas.width)
        let h = cfg.camShape == .circle ? w : w * 3 / 4
        var x = CGFloat(cfg.camX) * canvas.width
        var y = CGFloat(cfg.camY) * canvas.height
        x = min(max(0, x), canvas.width - w)
        y = min(max(0, y), canvas.height - h)
        return CGRect(x: x, y: y, width: w, height: h).integral
    }

    /// Chuyển từ gốc trên-trái sang toạ độ Core Image (gốc dưới-trái)
    func toCI(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: canvas.height - r.maxY, width: r.width, height: r.height)
    }
}
