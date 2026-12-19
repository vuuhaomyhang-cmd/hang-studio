import Foundation
import CoreImage
import CoreVideo
import Vision
import CoreGraphics

/// Thông số 1 preset làm đẹp
struct BeautyParams {
    var smooth: Double        // mịn da
    var brighten: Double      // sáng da
    var temperature: Double   // + ấm, - lạnh (Kelvin lệch)
    var tint: Double
    var eyeBright: Double     // sáng vùng mắt
    var lip: (r: Double, g: Double, b: Double, a: Double)
    var blush: (r: Double, g: Double, b: Double, a: Double)
    var glow: Double          // da căng bóng

    static func of(_ p: BeautyPreset) -> BeautyParams? {
        switch p {
        case .off: return nil
        case .natural:
            return BeautyParams(smooth: 0.45, brighten: 0.10, temperature: 0, tint: 0, eyeBright: 0,
                                lip: (0, 0, 0, 0), blush: (0, 0, 0, 0), glow: 0)
        case .bright:
            return BeautyParams(smooth: 0.65, brighten: 0.25, temperature: -450, tint: 0, eyeBright: 0.30,
                                lip: (0.86, 0.52, 0.56, 0.40), blush: (0, 0, 0, 0), glow: 0)
        case .rosy:
            return BeautyParams(smooth: 0.60, brighten: 0.14, temperature: 450, tint: 4, eyeBright: 0.10,
                                lip: (0.96, 0.48, 0.42, 0.45), blush: (0.95, 0.42, 0.48, 0.32), glow: 0.40)
        }
    }
}

/// Các mặt nạ khuôn mặt (ảnh xám, cùng kích thước khung webcam)
private struct FaceMasks {
    var skin: CIImage
    var lips: CIImage
    var cheeks: CIImage
    var underEyes: CIImage
    var faceWidth: CGFloat
}

/// Xử lý webcam: làm đẹp (chỉ vùng da mặt) → làm mờ nền / xoá phông.
final class CameraProcessor: @unchecked Sendable {
    private let ctx: CIContext
    private let segRequest: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    private let seqHandler = VNSequenceRequestHandler()
    private let faceRequest = VNDetectFaceLandmarksRequest()

    private var prevMask: CVPixelBuffer?
    private var maskPool: CVPixelBufferPool?
    private var maskPoolSize = CGSize.zero
    private var outPool: CVPixelBufferPool?
    private var outPoolSize = CGSize.zero

    private var frameIndex = 0
    private var face: FaceMasks?
    private var faceMiss = 0
    private var smoothPts: [String: [CGPoint]] = [:]
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    init(ctx: CIContext) { self.ctx = ctx }

    func reset() {
        prevMask = nil
        face = nil
        smoothPts = [:]
    }

    func process(_ pb: CVPixelBuffer, config cfg: CaptureConfig) -> CVPixelBuffer? {
        frameIndex += 1
        var img = CIImage(cvPixelBuffer: pb)
        let ext = img.extent

        if let p = BeautyParams.of(cfg.beauty), cfg.beautyIntensity > 0.01 {
            if frameIndex % 2 == 0 || face == nil { updateFace(pb, size: ext.size) }
            if let f = face { img = applyBeauty(img, f, p, cfg.beautyIntensity) }
        } else {
            face = nil
        }

        switch cfg.bgMode {
        case .none:
            prevMask = nil
        case .blur:
            if let mask = personMask(pb, extent: ext) {
                let sigma = 3 + cfg.blurAmount * 27
                let blurred = CameraProcessor.lowResBlur(img, sigma: sigma, scale: 0.25, ext: ext)
                img = img.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: blurred, kCIInputMaskImageKey: mask])
            }
        case .remove:
            if let mask = personMask(pb, extent: ext) {
                img = img.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: CIImage.clear.cropped(to: ext), kCIInputMaskImageKey: mask])
            }
        }

        if outPool == nil || outPoolSize != ext.size {
            outPool = Compositor.makePool(ext.size)
            outPoolSize = ext.size
        }
        guard let outPool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, outPool, &out)
        guard let out else { return nil }
        ctx.render(img, to: out, bounds: ext, colorSpace: srgb)
        return out
    }

    // MARK: - Tách người

    /// Ảnh mặt nạ: KHÔNG gán không gian màu để giá trị xám không bị biến đổi gamma
    private static func maskImage(_ pb: CVPixelBuffer) -> CIImage {
        CIImage(cvPixelBuffer: pb, options: [.colorSpace: NSNull()])
    }

    private static func gray(_ img: CIImage) -> CIImage {
        img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
    }

    private static func scale(_ img: CIImage, _ k: Double) -> CIImage {
        img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
    }

    /// Blur ở độ phân giải thấp rồi phóng lên (nhanh hơn nhiều, kết quả gần như nhau)
    private static func lowResBlur(_ img: CIImage, sigma: Double, scale k: CGFloat, ext: CGRect) -> CIImage {
        let small = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        let smallExt = small.extent
        return small.clampedToExtent().applyingGaussianBlur(sigma: sigma * Double(k)).cropped(to: smallExt)
            .transformed(by: CGAffineTransform(scaleX: ext.width / smallExt.width, y: ext.height / smallExt.height))
            .cropped(to: ext)
    }

    /// Mặt nạ người, làm mượt theo thời gian để viền không nhấp nháy
    private func personMask(_ pb: CVPixelBuffer, extent: CGRect) -> CIImage? {
        do { try seqHandler.perform([segRequest], on: pb, orientation: .up) } catch { return nil }
        guard let m = segRequest.results?.first?.pixelBuffer else { return nil }
        var mask = CameraProcessor.gray(CameraProcessor.maskImage(m))
        let size = mask.extent.size

        if let prev = prevMask, CGFloat(CVPixelBufferGetWidth(prev)) == size.width,
           CGFloat(CVPixelBufferGetHeight(prev)) == size.height {
            // trộn 60% khung mới + 40% khung trước (alpha giữ nguyên 1)
            mask = CameraProcessor.maskImage(prev).applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: mask, kCIInputTimeKey: 0.6])
        }
        // Ghi ra bộ đệm riêng để chuỗi xử lý không dài ra mãi
        if maskPool == nil || maskPoolSize != size {
            maskPool = Compositor.makePool(size)
            maskPoolSize = size
        }
        if let maskPool {
            var buf: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, maskPool, &buf)
            if let buf {
                ctx.render(mask, to: buf, bounds: CGRect(origin: .zero, size: size), colorSpace: nil)
                prevMask = buf
                mask = CameraProcessor.maskImage(buf)
            }
        }
        let sx = extent.width / size.width, sy = extent.height / size.height
        // làm mềm viền ở độ phân giải của mặt nạ (rẻ) rồi phóng lên
        let mext = mask.extent
        return mask.clampedToExtent().applyingGaussianBlur(sigma: 1.0).cropped(to: mext)
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.25])
            .cropped(to: extent)
    }

    // MARK: - Khuôn mặt

    private func ema(_ key: String, _ pts: [CGPoint]) -> [CGPoint] {
        guard let prev = smoothPts[key], prev.count == pts.count else { smoothPts[key] = pts; return pts }
        let out = zip(prev, pts).map { CGPoint(x: $0.x * 0.45 + $1.x * 0.55, y: $0.y * 0.45 + $1.y * 0.55) }
        smoothPts[key] = out
        return out
    }

    private func updateFace(_ pb: CVPixelBuffer, size: CGSize) {
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up)
        try? handler.perform([faceRequest])
        guard let obs = faceRequest.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }),
              let lm = obs.landmarks else {
            faceMiss += 1
            if faceMiss > 8 { face = nil; smoothPts = [:] }
            return
        }
        faceMiss = 0
        func pts(_ k: String, _ r: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            guard let r else { return [] }
            return ema(k, r.pointsInImage(imageSize: size))
        }
        let contour = pts("contour", lm.faceContour)
        let lEye = pts("leye", lm.leftEye), rEye = pts("reye", lm.rightEye)
        let lBrow = pts("lbrow", lm.leftEyebrow), rBrow = pts("rbrow", lm.rightEyebrow)
        let outer = pts("olips", lm.outerLips), inner = pts("ilips", lm.innerLips)
        guard contour.count > 4 else { return }

        let faceW = obs.boundingBox.width * size.width
        let faceH = obs.boundingBox.height * size.height
        let k: CGFloat = 0.25   // vẽ mặt nạ ở 1/4 độ phân giải rồi phóng lên
        let w = Int(size.width * k), h = Int(size.height * k)

        func draw(_ body: (CGContext) -> Void) -> CIImage {
            guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return CIImage.black }
            c.setFillColor(gray: 0, alpha: 1)
            c.fill(CGRect(x: 0, y: 0, width: w, height: h))
            c.scaleBy(x: k, y: k)
            body(c)
            guard let cg = c.makeImage() else { return CIImage.black }
            return CIImage(cgImage: cg, options: [.colorSpace: NSNull()])   // vẫn ở 1/4 độ phân giải
        }
        func poly(_ c: CGContext, _ p: [CGPoint], gray: CGFloat, grow: CGFloat = 1) {
            guard p.count > 2 else { return }
            let cx = p.map(\.x).reduce(0, +) / CGFloat(p.count)
            let cy = p.map(\.y).reduce(0, +) / CGFloat(p.count)
            let g = p.map { CGPoint(x: cx + ($0.x - cx) * grow, y: cy + ($0.y - cy) * grow) }
            c.setFillColor(gray: gray, alpha: 1)
            c.addLines(between: g)
            c.closePath()
            c.fillPath()
        }
        func center(_ p: [CGPoint]) -> CGPoint {
            guard !p.isEmpty else { return .zero }
            return CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
        }
        // làm mờ viền ở 1/4 độ phân giải rồi phóng lên đúng kích thước khung
        func feather(_ img: CIImage, _ sigma: CGFloat) -> CIImage {
            let e = img.extent
            return CameraProcessor.gray(img).clampedToExtent().applyingGaussianBlur(sigma: Double(sigma * k))
                .cropped(to: e)
                .transformed(by: CGAffineTransform(scaleX: size.width / e.width, y: size.height / e.height))
        }

        // Vùng da: đường viền hàm + vòm trán (ước lượng), trừ mắt, lông mày, môi
        let a = contour.first!, b = contour.last!
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        let chin = contour.min(by: { $0.y < $1.y })!
        let rx = hypot(b.x - a.x, b.y - a.y) / 2
        let ry = max(faceH * 0.35, hypot(chin.x - mid.x, chin.y - mid.y) * 0.75)
        let ang0 = atan2(b.y - a.y, b.x - a.x)
        // Vòm trán phải nằm ở phía đối diện cằm
        let perp = CGPoint(x: -sin(ang0), y: cos(ang0))
        let towardChin = (chin.x - mid.x) * perp.x + (chin.y - mid.y) * perp.y
        let dir: CGFloat = towardChin > 0 ? -1 : 1
        var oval = contour
        for i in 1..<24 {
            let t = ang0 + dir * CGFloat.pi * CGFloat(i) / 24  // từ b vòng qua trán về a
            let ux = cos(t), uy = sin(t)
            // trục dọc của elip theo hướng vuông góc a→b
            let along = ux * cos(ang0) + uy * sin(ang0)
            let across = -ux * sin(ang0) + uy * cos(ang0)
            oval.append(CGPoint(x: mid.x + along * rx * cos(ang0) - across * ry * sin(ang0),
                                y: mid.y + along * rx * sin(ang0) + across * ry * cos(ang0)))
        }
        let skin = draw { c in
            poly(c, oval, gray: 1, grow: 0.97)
            poly(c, lEye, gray: 0, grow: 1.7)
            poly(c, rEye, gray: 0, grow: 1.7)
            poly(c, lBrow, gray: 0, grow: 1.4)
            poly(c, rBrow, gray: 0, grow: 1.4)
            poly(c, outer, gray: 0, grow: 1.1)
        }
        let lips = draw { c in
            poly(c, outer, gray: 1)
            poly(c, inner, gray: 0, grow: 1.05)
        }
        let fc = center(contour)
        let le = center(lEye), re = center(rEye)
        let cheeks = draw { c in
            c.setFillColor(gray: 1, alpha: 1)
            for e in [le, re] where e != .zero {
                let out: CGFloat = e.x < fc.x ? -1 : 1
                let cc = CGPoint(x: e.x + out * faceW * 0.07, y: e.y - faceH * 0.26)
                c.fillEllipse(in: CGRect(x: cc.x - faceW * 0.13, y: cc.y - faceW * 0.08, width: faceW * 0.26, height: faceW * 0.16))
            }
        }
        let under = draw { c in
            c.setFillColor(gray: 1, alpha: 1)
            for e in [le, re] where e != .zero {
                let cc = CGPoint(x: e.x, y: e.y - faceH * 0.08)
                c.fillEllipse(in: CGRect(x: cc.x - faceW * 0.11, y: cc.y - faceW * 0.045, width: faceW * 0.22, height: faceW * 0.09))
            }
        }
        face = FaceMasks(skin: feather(skin, faceW * 0.025),
                         lips: feather(lips, max(1.5, faceW * 0.006)),
                         cheeks: feather(cheeks, faceW * 0.06),
                         underEyes: feather(under, faceW * 0.03),
                         faceWidth: faceW)
    }

    private func applyBeauty(_ img: CIImage, _ f: FaceMasks, _ p: BeautyParams, _ intensity: Double) -> CIImage {
        let ext = img.extent
        let I = intensity
        func blend(_ top: CIImage, over base: CIImage, mask: CIImage) -> CIImage {
            top.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: mask])
        }
        var out = img

        // 1. Mịn da (giữ lại một phần kết cấu nhờ mặt nạ < 1)
        if p.smooth > 0 {
            let sigma = max(2.0, Double(f.faceWidth) * 0.011)
            let blurred = CameraProcessor.lowResBlur(img, sigma: sigma, scale: 0.5, ext: ext)
            out = blend(blurred, over: img, mask: CameraProcessor.scale(f.skin, min(0.9, p.smooth * 0.85 * I)))
        }
        // 2. Sáng da
        if p.brighten > 0 {
            let b = out.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.7 * p.brighten * I])
            out = blend(b, over: out, mask: f.skin)
        }
        // 3. Sáng vùng mắt
        if p.eyeBright > 0 {
            let b = out.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.6 * p.eyeBright * I])
            out = blend(b, over: out, mask: f.underEyes)
        }
        // 4. Da căng bóng
        if p.glow > 0 {
            let g = out.applyingFilter("CIBloom", parameters: [kCIInputRadiusKey: 8, kCIInputIntensityKey: 0.6]).cropped(to: ext)
            out = blend(g, over: out, mask: CameraProcessor.scale(f.skin, p.glow * 0.5 * I))
        }
        // 5. Má hồng
        if p.blush.a > 0 {
            let col = CIImage(color: CIColor(red: p.blush.r, green: p.blush.g, blue: p.blush.b)).cropped(to: ext)
            let tinted = col.applyingFilter("CIColorBlendMode", parameters: [kCIInputBackgroundImageKey: out])
            out = blend(tinted, over: out, mask: CameraProcessor.scale(f.cheeks, p.blush.a * I))
        }
        // 6. Son môi
        if p.lip.a > 0 {
            let col = CIImage(color: CIColor(red: p.lip.r, green: p.lip.g, blue: p.lip.b)).cropped(to: ext)
            let tinted = col.applyingFilter("CIColorBlendMode", parameters: [kCIInputBackgroundImageKey: out])
            out = blend(tinted, over: out, mask: CameraProcessor.scale(f.lips, p.lip.a * I))
        }
        // 7. Tông màu tổng (rất nhẹ)
        if p.temperature != 0 || p.tint != 0 {
            out = out.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500 + p.temperature * I, y: p.tint * I),
                "inputTargetNeutral": CIVector(x: 6500, y: 0),
            ])
        }
        return out.cropped(to: ext)
    }
}
