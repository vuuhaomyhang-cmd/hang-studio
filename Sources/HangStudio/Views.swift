import SwiftUI
import AppKit
import AVFoundation
import CoreVideo

// MARK: - Cửa sổ chính

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 14) {
                PreviewArea()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .top) {
                        if let b = model.banner { BannerView(banner: b).padding(.top, 10) }
                    }
                ControlBar()
            }
            .padding(.horizontal, 18)
            .padding(.top, 30)
            .padding(.bottom, 16)

            if model.showSettings {
                Divider().overlay(Color.white.opacity(0.06))
                SettingsPanel().frame(width: 310)
            }
        }
        .background(Color(white: 0.085))
        .preferredColorScheme(.dark)
        .frame(minWidth: 960, minHeight: 600)
        .sheet(isPresented: $model.showLibrary) { LibraryView().environmentObject(model) }
        .sheet(isPresented: $model.showPermissions) { PermissionsView().environmentObject(model) }
        .animation(.easeOut(duration: 0.2), value: model.showSettings)
        .animation(.easeOut(duration: 0.2), value: model.banner)
    }
}

struct BannerView: View {
    let banner: Banner
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: banner.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(banner.isWarning ? Color.yellow : Color.green)
            Text(banner.text).font(.system(size: 12.5, weight: .medium)).lineLimit(2)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

// MARK: - Vùng xem trước

final class PreviewNSView: NSView {
    private var current: CVPixelBuffer?
    var onVisibility: ((Bool) -> Void)?
    var isMain = true
    private var obs: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ pb: CVPixelBuffer) {
        current = pb
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue()
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let o = obs { NotificationCenter.default.removeObserver(o) }
        guard let w = window else { return }
        if isMain {
            // Không cho toàn màn hình: app toàn màn hình sẽ che hết, video chỉ còn hình nền
            w.collectionBehavior.remove(.fullScreenPrimary)
            w.collectionBehavior.insert(.fullScreenNone)
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                self?.onVisibility?(false)
            }
        }
        obs = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in
            self?.onVisibility?(w.occlusionState.contains(.visible) && !w.isMiniaturized)
        }
    }
}

struct PreviewLayerView: NSViewRepresentable {
    let model: AppModel
    func makeNSView(context: Context) -> PreviewNSView {
        let v = PreviewNSView()
        model.previewView = v
        // Cửa sổ chính bị che/thu nhỏ → hiện cửa sổ xem trước nhỏ (vẫn quay bình thường)
        v.onVisibility = { visible in model.setMainVisible(visible) }
        return v
    }
    func updateNSView(_ nsView: PreviewNSView, context: Context) {}
}

struct PreviewArea: View {
    @EnvironmentObject var model: AppModel
    @State private var dragStart: CGPoint?
    @State private var resizeStart: Double?
    @State private var hovering = false

    var body: some View {
        GeometryReader { geo in
            let canvas = model.layout.canvas
            let s = min(geo.size.width / canvas.width, geo.size.height / canvas.height)
            let fit = CGSize(width: canvas.width * s, height: canvas.height * s)
            ZStack(alignment: .topLeading) {
                PreviewLayerView(model: model)
                    .frame(width: fit.width, height: fit.height)
                if !model.perms.screen {
                    VStack(spacing: 10) {
                        Image(systemName: "rectangle.dashed.badge.record").font(.system(size: 40))
                        Text("Chưa có quyền quay màn hình").font(.headline)
                        Button("Cấp quyền") { model.showPermissions = true }
                    }
                    .foregroundStyle(.secondary)
                    .frame(width: fit.width, height: fit.height)
                }
                if model.config.camEnabled && model.perms.camera == .authorized {
                    camHandle(fit: fit, scale: s)
                }
            }
            .frame(width: fit.width, height: fit.height)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.08)))
            .overlay(alignment: .topLeading) {
                if model.isRecording {
                    HStack(spacing: 6) {
                        Circle().fill(Color.red).frame(width: 8, height: 8)
                        Text("REC  \(model.elapsedText)").font(.system(size: 12, weight: .semibold, design: .monospaced))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(10)
                }
            }
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
    }

    @ViewBuilder
    private func camHandle(fit: CGSize, scale s: CGFloat) -> some View {
        let r = model.layout.camRect(model.config)
        let frame = CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s)
        let shape = model.config.camShape
        ZStack(alignment: .bottomTrailing) {
            Group {
                if shape == .circle {
                    Circle().strokeBorder(Color.white.opacity(hovering ? 0.7 : 0), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                } else {
                    RoundedRectangle(cornerRadius: min(frame.width, frame.height) * 0.12)
                        .strokeBorder(Color.white.opacity(hovering ? 0.7 : 0), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                }
            }
            .frame(width: frame.width, height: frame.height)
            .contentShape(Rectangle())

            // Tay nắm đổi kích thước
            Circle()
                .fill(Color.white)
                .frame(width: 14, height: 14)
                .shadow(radius: 2)
                .opacity(hovering || resizeStart != nil ? 1 : 0)
                .offset(x: shape == .circle ? -frame.width * 0.12 : 4, y: shape == .circle ? -frame.height * 0.12 : 4)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { v in
                            if resizeStart == nil { resizeStart = model.config.camW }
                            model.resizeCam(width: resizeStart! + Double(v.translation.width / fit.width))
                        }
                        .onEnded { _ in resizeStart = nil }
                )
                .onHover { inside in if inside { NSCursor.crosshair.push() } else { NSCursor.pop() } }
        }
        .frame(width: frame.width, height: frame.height)
        .onHover { hovering = $0 }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { v in
                    if dragStart == nil { dragStart = CGPoint(x: model.config.camX, y: model.config.camY) }
                    model.moveCam(x: Double(dragStart!.x + v.translation.width / fit.width),
                                  y: Double(dragStart!.y + v.translation.height / fit.height))
                }
                .onEnded { _ in dragStart = nil }
        )
        .offset(x: frame.minX, y: frame.minY)
        .help("Kéo để di chuyển, kéo chấm trắng để đổi kích thước")
    }
}

// MARK: - Thanh công cụ

struct ControlBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack {
            HStack(spacing: 40) {
                ToolButton(icon: "photo.stack", label: "Thư viện") { model.showLibrary = true }
                RecordButton()
                ToolButton(icon: "camera.viewfinder", label: "Chụp") { model.snapshot() }
            }
            HStack {
                MicMeter(level: model.micLevel)
                    .help("Mức âm lượng micro")
                Spacer()
                Button {
                    model.showSettings.toggle()
                } label: {
                    Image(systemName: "gearshape.fill").font(.system(size: 17))
                        .foregroundStyle(model.showSettings ? Color.white : Color.secondary)
                        .frame(width: 38, height: 38)
                        .background(Color.white.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Cài đặt")
            }
        }
        .frame(height: 86)
    }
}

struct ToolButton: View {
    let icon: String
    let label: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 19, weight: .medium))
                    .frame(width: 48, height: 48)
                    .background(Color.white.opacity(hover ? 0.14 : 0.08), in: Circle())
                Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct RecordButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Button { model.toggleRecording() } label: {
            VStack(spacing: 5) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.9), lineWidth: 3).frame(width: 66, height: 66)
                    if model.isRecording {
                        RoundedRectangle(cornerRadius: 6).fill(Color.red).frame(width: 26, height: 26)
                    } else if let n = model.countdown {
                        Circle().fill(Color.red).frame(width: 54, height: 54)
                        Text("\(n)").font(.system(size: 24, weight: .bold)).foregroundStyle(.white)
                    } else if model.isFinishing {
                        Circle().fill(Color.red.opacity(0.5)).frame(width: 54, height: 54)
                        ProgressView().controlSize(.small)
                    } else {
                        Circle().fill(Color.red).frame(width: 54, height: 54)
                    }
                }
                Text(model.isRecording ? model.elapsedText : (model.countdown != nil ? "Huỷ" : "Quay"))
                    .font(.system(size: 11, weight: model.isRecording ? .semibold : .regular, design: model.isRecording ? .monospaced : .default))
                    .foregroundStyle(model.isRecording ? Color.red : Color.secondary)
            }
        }
        .buttonStyle(.plain)
        .animation(.spring(duration: 0.25), value: model.isRecording)
        .help("Bắt đầu / dừng quay (⌘⇧R)")
    }
}

struct MicMeter: View {
    let level: Float
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "mic.fill").font(.system(size: 12)).foregroundStyle(.secondary)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule().fill(level > 0.9 ? Color.red : (level > 0.6 ? Color.yellow : Color.green))
                        .frame(width: g.size.width * CGFloat(min(1, sqrt(level))))
                }
            }
            .frame(width: 90, height: 6)
        }
    }
}

// MARK: - Màn đếm ngược (cửa sổ của app → tự động bị loại khỏi bản quay)

@MainActor
final class CountdownWindow {
    private let panel: NSPanel
    private let host: NSHostingView<CountdownView>

    init(displayID: UInt32) {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        } ?? NSScreen.main
        let size = CGSize(width: 220, height: 220)
        let f = screen?.frame ?? .zero
        let rect = CGRect(x: f.midX - size.width / 2, y: f.midY - size.height / 2, width: size.width, height: size.height)
        panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        host = NSHostingView(rootView: CountdownView(number: 3))
        panel.contentView = host
    }

    func show(_ n: Int) {
        host.rootView = CountdownView(number: n)
        panel.orderFrontRegardless()
    }

    func close() { panel.orderOut(nil) }
}

struct CountdownView: View {
    let number: Int
    var body: some View {
        ZStack {
            Circle().fill(.black.opacity(0.6))
            Text("\(number)").font(.system(size: 110, weight: .bold, design: .rounded)).foregroundStyle(.white)
        }
        .padding(10)
    }
}


// MARK: - Cửa sổ xem trước nhỏ (nổi trên mọi cửa sổ, đi theo mọi Space, bị loại khỏi video)

@MainActor
final class MiniPreviewWindow: NSObject, NSWindowDelegate {
    let panel: NSPanel
    let preview = PreviewNSView()
    var onClose: (() -> Void)?

    init(model: AppModel) {
        let c = model.layout.canvas
        let w: CGFloat = 380
        let h = w * c.height / c.width
        let vf = NSScreen.main?.visibleFrame ?? .zero
        panel = NSPanel(contentRect: CGRect(x: vf.maxX - w - 20, y: vf.minY + 20, width: w, height: h),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel, .fullSizeContentView],
                        backing: .buffered, defer: false)
        super.init()
        panel.title = "Xem trước"
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentAspectRatio = CGSize(width: c.width, height: c.height)
        panel.minSize = CGSize(width: 220, height: 220 * c.height / c.width)
        panel.backgroundColor = .black
        panel.delegate = self
        preview.isMain = false
        let host = NSHostingView(rootView: MiniOverlay().environmentObject(model))
        let root = NSView()
        preview.translatesAutoresizingMaskIntoConstraints = false
        host.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(preview)
        root.addSubview(host)
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: root.leadingAnchor), preview.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            preview.topAnchor.constraint(equalTo: root.topAnchor), preview.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: root.leadingAnchor), host.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            host.bottomAnchor.constraint(equalTo: root.bottomAnchor), host.heightAnchor.constraint(equalToConstant: 46),
        ])
        panel.contentView = root
    }

    func show() { panel.orderFrontRegardless() }
    func hide() { panel.orderOut(nil) }
    var isVisible: Bool { panel.isVisible }

    func windowWillClose(_ notification: Notification) { onClose?() }
}

struct MiniOverlay: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        HStack(spacing: 10) {
            Button { model.toggleRecording() } label: {
                ZStack {
                    Circle().stroke(Color.white, lineWidth: 2).frame(width: 28, height: 28)
                    if model.isRecording { RoundedRectangle(cornerRadius: 3).fill(Color.red).frame(width: 11, height: 11) }
                    else { Circle().fill(Color.red).frame(width: 22, height: 22) }
                }
            }
            .buttonStyle(.plain)
            .help("Bắt đầu / dừng quay (⌘⇧R)")
            if model.isRecording {
                Text(model.elapsedText).font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(.red)
            } else if let n = model.countdown {
                Text("\(n)").font(.system(size: 13, weight: .bold))
            }
            Spacer()
            Button { model.snapshot() } label: { Image(systemName: "camera.viewfinder") }.buttonStyle(.plain).help("Chụp")
            Button {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.buttonStyle(.plain).help("Mở cửa sổ chính")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
    }
}
