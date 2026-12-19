import SwiftUI
import AppKit
import AVFoundation

// MARK: - Bảng cài đặt

struct SettingsPanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Section2("Màn hình", icon: "display") {
                    Picker("Màn hình", selection: $model.config.displayID) {
                        ForEach(model.displays) { Text($0.name).tag($0.id) }
                    }
                    Picker("Khung hình", selection: $model.config.aspect) {
                        ForEach(AspectMode.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Ẩn thanh menu macOS khỏi video", isOn: $model.config.hideMenuBar)
                }
                .disabled(model.isRecording)

                Section2("Webcam", icon: "web.camera") {
                    Toggle("Bật webcam", isOn: $model.config.camEnabled)
                    Picker("Camera", selection: $model.config.cameraUID) {
                        ForEach(model.cameras) { Text($0.name).tag($0.id) }
                    }
                    Text("Hình dạng").foregroundStyle(.secondary)
                    Picker("Hình dạng", selection: $model.config.camShape) {
                        ForEach(CamShape.allCases) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                    Toggle("Lật gương", isOn: $model.config.camMirror)
                    Text("Nền").foregroundStyle(.secondary)
                    Picker("Nền", selection: $model.config.bgMode) {
                        ForEach(BackgroundMode.allCases) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                    if model.config.bgMode == .blur {
                        LabeledSlider(title: "Độ mờ", value: $model.config.blurAmount)
                    }
                }

                Section2("Làm đẹp", icon: "sparkles") {
                    Text("Preset").foregroundStyle(.secondary)
                    Picker("Preset", selection: $model.config.beauty) {
                        ForEach(BeautyPreset.allCases) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                    if model.config.beauty != .off {
                        LabeledSlider(title: "Cường độ", value: $model.config.beautyIntensity)
                    }
                }

                Section2("Âm thanh", icon: "waveform") {
                    Picker("Micro", selection: $model.config.micUID) {
                        ForEach(model.mics) { m in
                            Text(m.isBluetooth ? "\(m.name) (Bluetooth)" : m.name).tag(m.id)
                        }
                    }
                    MicMeter(level: model.micLevel)
                    if model.selectedMicIsBluetooth {
                        Text("Mic Bluetooth sẽ làm giảm chất lượng âm thanh. Nên dùng mic có dây hoặc mic của máy.")
                            .font(.caption).foregroundStyle(.yellow)
                    }
                    Toggle("Lọc tiếng vọng (tắt khi đeo tai nghe)", isOn: $model.config.echoCancel)
                    LabeledSlider(title: "Âm thanh trong máy", value: $model.config.systemVolume, range: 0...1.5)
                    LabeledSlider(title: "Micro", value: $model.config.micVolume, range: 0...2)
                    Toggle("Ghi kèm 2 track riêng để edit", isOn: $model.config.separateTracks)
                        .disabled(model.isRecording)
                }

                Section2("Chất lượng", icon: "dial.medium") {
                    Text("Độ phân giải").foregroundStyle(.secondary)
                    Picker("Độ phân giải", selection: $model.config.quality) {
                        ForEach(Quality.allCases) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                    Text("Khung hình/giây").foregroundStyle(.secondary)
                    Picker("Khung hình/giây", selection: $model.config.fps) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }.pickerStyle(.segmented).labelsHidden()
                    Picker("Nén", selection: $model.config.codec) {
                        ForEach(VideoCodec.allCases) { Text($0.label).tag($0) }
                    }
                    Text("Kích thước video: \(Int(model.layout.canvas.width))×\(Int(model.layout.canvas.height))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .disabled(model.isRecording)

                HStack {
                    Button {
                        NSWorkspace.shared.open(Storage.folder)
                    } label: { Label("Mở thư mục video", systemImage: "folder") }
                    Spacer()
                    Button("Quyền truy cập") { model.refreshPerms(); model.showPermissions = true }
                }
                .font(.system(size: 12))
            }
            .padding(18)
            .padding(.top, 14)
        }
        .background(Color(white: 0.11))
    }
}

struct Section2<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: Content
    init(_ title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title; self.icon = icon; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon).font(.system(size: 13, weight: .semibold))
            VStack(alignment: .leading, spacing: 9) { content }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .font(.system(size: 12))
    }
}

struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value * 100))%").foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: $value, in: range)
        }
    }
}

// MARK: - Thư viện

struct VideoItem: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    var date: Date
    var duration: Double = 0
    var thumb: NSImage?
    static func == (a: VideoItem, b: VideoItem) -> Bool { a.url == b.url && a.duration == b.duration && (a.thumb == nil) == (b.thumb == nil) }
    func hash(into h: inout Hasher) { h.combine(url) }
}

struct LibraryView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var items: [VideoItem] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Thư viện").font(.title3.weight(.semibold))
                Spacer()
                Button { NSWorkspace.shared.open(Storage.folder) } label: { Label("Mở thư mục", systemImage: "folder") }
                Button("Đóng") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "film.stack").font(.system(size: 36)).foregroundStyle(.secondary)
                    Text("Chưa có video nào").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items) { item in
                    HStack(spacing: 14) {
                        Group {
                            if let t = item.thumb { Image(nsImage: t).resizable().aspectRatio(contentMode: .fill) }
                            else { Color.white.opacity(0.06) }
                        }
                        .frame(width: 128, height: 76)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.url.lastPathComponent).font(.system(size: 13, weight: .medium))
                            Text("\(Self.fmtDuration(item.duration))  ·  \(item.date.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Mở") { NSWorkspace.shared.open(item.url) }
                        Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: { Image(systemName: "magnifyingglass") }
                            .help("Hiện trong Finder")
                        Button(role: .destructive) { trash(item) } label: { Image(systemName: "trash") }
                            .help("Xoá vào Thùng rác")
                    }
                    .padding(.vertical, 4)
                    .onTapGesture(count: 2) { NSWorkspace.shared.open(item.url) }
                }
            }
        }
        .frame(width: 760, height: 540)
        .task { await load() }
    }

    static func fmtDuration(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    private func trash(_ item: VideoItem) {
        NSWorkspace.shared.recycle([item.url]) { _, _ in
            Task { @MainActor in items.removeAll { $0.url == item.url } }
        }
    }

    private func load() async {
        let urls = Storage.videos()
        items = urls.map { u in
            VideoItem(url: u, date: (try? u.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date())
        }
        for (i, u) in urls.enumerated() {
            let asset = AVURLAsset(url: u)
            let dur = (try? await asset.load(.duration))?.seconds ?? 0
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 320, height: 200)
            var thumb: NSImage?
            if let (cg, _) = try? await gen.image(at: CMTime(seconds: min(1, dur / 2), preferredTimescale: 600)) {
                thumb = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            if i < items.count, items[i].url == u {
                items[i].duration = dur.isFinite ? dur : 0
                items[i].thumb = thumb
            }
        }
    }
}

// MARK: - Quyền truy cập

struct PermissionsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Chào mừng đến Hằng Studio").font(.title2.weight(.semibold))
            Text("App cần 3 quyền để quay. Bấm lần lượt từng nút bên dưới. Mọi thứ đều xử lý trên máy, không gửi đi đâu.")
                .font(.callout).foregroundStyle(.secondary)

            PermRow(step: 1, title: "Quay màn hình", detail: "Để ghi lại nội dung màn hình và âm thanh trong máy.",
                    ok: model.perms.screen, action: model.requestScreen,
                    settings: { model.openSettings("Privacy_ScreenCapture") })
            PermRow(step: 2, title: "Camera", detail: "Để hiện khung webcam trong video.",
                    ok: model.perms.camera == .authorized, action: model.requestCamera,
                    settings: { model.openSettings("Privacy_Camera") })
            PermRow(step: 3, title: "Micro", detail: "Để ghi giọng nói của chị.",
                    ok: model.perms.mic == .authorized, action: model.requestMic,
                    settings: { model.openSettings("Privacy_Microphone") })

            Text("Sau khi bật quyền Quay màn hình trong Cài đặt hệ thống, macOS cần mở lại app thì quyền mới có hiệu lực.")
                .font(.caption).foregroundStyle(.secondary)

            HStack {
                Button("Kiểm tra lại") { model.refreshPerms(); model.startSources() }
                Button("Mở lại app") { model.relaunch() }
                Spacer()
                Button(model.perms.allGood ? "Bắt đầu dùng" : "Để sau") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 540)
        .onReceive(Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()) { _ in
            let before = model.perms
            model.refreshPerms()
            if before != model.perms { model.startSources() }
        }
    }
}

struct PermRow: View {
    let step: Int
    let title: String
    let detail: String
    let ok: Bool
    let action: () -> Void
    let settings: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(ok ? Color.green : Color.white.opacity(0.1)).frame(width: 28, height: 28)
                if ok { Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)) }
                else { Text("\(step)").font(.system(size: 13, weight: .semibold)) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if ok {
                Text("Đã cấp").font(.caption).foregroundStyle(.green)
            } else {
                Button("Cấp quyền", action: action)
                Button("Mở Cài đặt", action: settings)
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}
