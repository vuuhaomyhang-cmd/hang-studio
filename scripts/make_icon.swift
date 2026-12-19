import AppKit
import CoreGraphics

// Vẽ icon 1024x1024: nền tối bo góc kiểu macOS + vòng webcam + chấm đỏ quay phim
let S: CGFloat = 1024
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0,
                          space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }

let inset: CGFloat = 100
let rect = CGRect(x: inset, y: inset, width: S - 2 * inset, height: S - 2 * inset)
let path = CGPath(roundedRect: rect, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.addPath(path); ctx.clip()
let grad = CGGradient(colorsSpace: cs, colors: [
    CGColor(red: 0.16, green: 0.16, blue: 0.20, alpha: 1),
    CGColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: S - inset), end: CGPoint(x: 0, y: inset), options: [])
ctx.restoreGState()

let c = CGPoint(x: S / 2, y: S / 2)
// vòng tròn webcam
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.9))
ctx.setLineWidth(46)
ctx.strokeEllipse(in: CGRect(x: c.x - 250, y: c.y - 250, width: 500, height: 500))
// chấm đỏ quay phim
ctx.setFillColor(CGColor(red: 1.0, green: 0.23, blue: 0.19, alpha: 1))
ctx.fillEllipse(in: CGRect(x: c.x - 130, y: c.y - 130, width: 260, height: 260))
// điểm sáng nhỏ
ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.35))
ctx.fillEllipse(in: CGRect(x: c.x - 80, y: c.y + 30, width: 60, height: 60))

guard let img = ctx.makeImage() else { exit(1) }
let rep = NSBitmapImageRep(cgImage: img)
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
