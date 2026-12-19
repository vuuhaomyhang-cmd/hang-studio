import SwiftUI
import AppKit
import Carbon.HIToolbox

@main
struct HangStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Hằng Studio", id: "main") {
            ContentView()
                .environmentObject(model)
                .onAppear { model.launch() }
        }
        .defaultSize(width: 1240, height: 780)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Quay") {
                // ⌘⇧R do phím tắt toàn cục xử lý (không gắn ở đây để tránh bấm 1 lần chạy 2 lần)
                Button(model.isRecording ? "Dừng quay  (⌘⇧R)" : "Bắt đầu quay  (⌘⇧R)") { model.toggleRecording() }
                Button("Chụp màn hình xem thử") { model.snapshot() }
                Button("Thư viện") { model.showLibrary = true }
            }
        }

        MenuBarExtra {
            MenuBarContent().environmentObject(model)
        } label: {
            Image(systemName: model.isRecording ? "record.circle.fill" : "record.circle")
        }
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.isRecording {
            Text("Đang quay  \(model.elapsedText)")
        }
        Button(model.isRecording ? "Dừng quay  (⌘⇧R)" : "Bắt đầu quay  (⌘⇧R)") { model.toggleRecording() }
        Button("Chụp màn hình xem thử") { model.snapshot() }
        Button("Cửa sổ xem trước nhỏ") { model.toggleMini() }
        Divider()
        Button("Mở Hằng Studio") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Mở thư mục video") { NSWorkspace.shared.open(Storage.folder) }
        Divider()
        Button("Thoát") {
            if model.isRecording {
                model.stopRecording { _ in NSApp.terminate(nil) }
            } else {
                NSApp.terminate(nil)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotKey: GlobalHotKey?
    private var activity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // Tắt App Nap: app chạy nền (cửa sổ bị che/thu nhỏ) vẫn quay đủ khung hình
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                         reason: "Quay màn hình và webcam")
        hotKey = GlobalHotKey(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(cmdKey | shiftKey)) {
            Task { @MainActor in AppModel.shared.toggleRecording() }
        }
        Task { @MainActor in AppModel.shared.launch() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        if model.isRecording {
            model.stopRecording { _ in NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
        return .terminateNow
    }
}

/// Phím tắt toàn cục (hoạt động cả khi app không ở phía trước), không cần quyền Trợ năng
final class GlobalHotKey {
    private var ref: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private static var action: (() -> Void)?

    init(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        GlobalHotKey.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            GlobalHotKey.action?()
            return noErr
        }, 1, &spec, nil, &handlerRef)
        let id = EventHotKeyID(signature: OSType(0x4853_5452), id: 1)
        RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}
