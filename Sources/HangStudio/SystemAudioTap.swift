import Foundation
import CoreAudio
import AVFoundation

/// Thu TOÀN BỘ tiếng phát ra của máy bằng Core Audio process tap (macOS 14.2+).
/// Khác ScreenCaptureKit: bắt được cả tiếng cuộc gọi Điện thoại/FaceTime
/// (tiếng người bên kia do tiến trình nền của hệ thống phát, SCK không thu).
/// Tiếng của chính Hằng Studio bị loại.
final class SystemAudioTap: @unchecked Sendable {
    var onAudio: ((AVAudioPCMBuffer, Double) -> Void)?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var format: AVAudioFormat?
    private let queue = DispatchQueue(label: "hang.tap", qos: .userInteractive)
    private var listener: AudioObjectPropertyListenerBlock?
    private var restartWork: DispatchWorkItem?
    private(set) var running = false

    struct TapError: LocalizedError {
        var step: String; var status: OSStatus
        var errorDescription: String? { "tap \(step) lỗi \(status)" }
    }

    func start() throws {
        stopIO()
        guard #available(macOS 14.2, *) else { throw TapError(step: "macOS cũ", status: -1) }

        var exclude: [AudioObjectID] = []
        if let me = Self.processObject(pid: getpid()) { exclude.append(me) }
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: exclude)
        desc.uuid = UUID()
        desc.name = "Hang Studio System Audio"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var tid = AudioObjectID(kAudioObjectUnknown)
        var st = AudioHardwareCreateProcessTap(desc, &tid)
        guard st == noErr else { throw TapError(step: "create", status: st) }
        tapID = tid

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        st = AudioObjectGetPropertyData(tid, &addr, 0, nil, &size, &asbd)
        guard st == noErr, let fmt = AVAudioFormat(streamDescription: &asbd) else {
            stopIO(); throw TapError(step: "format", status: st)
        }
        format = fmt

        // Thiết bị gộp chỉ chứa tap (không gộp loa/AirPods để không mở micro AirPods → tránh tụt chất lượng)
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Hang Studio Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        st = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg)
        guard st == noErr else { stopIO(); throw TapError(step: "aggregate", status: st) }
        aggID = agg

        var pid: AudioDeviceIOProcID?
        st = AudioDeviceCreateIOProcIDWithBlock(&pid, agg, queue) { [weak self] _, inData, inTime, _, _ in
            self?.handle(inData, inTime)
        }
        guard st == noErr, let pid else { stopIO(); throw TapError(step: "ioproc", status: st) }
        procID = pid
        st = AudioDeviceStart(agg, pid)
        guard st == noErr else { stopIO(); throw TapError(step: "start", status: st) }
        running = true
        installListener()
        Log.write("tap: chạy, fmt=\(fmt)")
    }

    func stop() {
        removeListener()
        stopIO()
    }

    private func stopIO() {
        if aggID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggID, procID)
                AudioDeviceDestroyIOProcID(aggID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggID)
        }
        if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) {
            AudioHardwareDestroyProcessTap(tapID)
        }
        procID = nil
        aggID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        running = false
    }

    private func handle(_ abl: UnsafePointer<AudioBufferList>, _ time: UnsafePointer<AudioTimeStamp>) {
        guard let fmt = format else { return }
        // Luồng của tap nằm ở cuối danh sách buffer
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
        let need = fmt.isInterleaved ? 1 : Int(fmt.channelCount)
        guard list.count >= need, need > 0 else { return }
        let own = AudioBufferList.allocate(maximumBuffers: need)
        defer { free(own.unsafeMutablePointer) }
        for i in 0..<need { own[i] = list[list.count - need + i] }
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: own.unsafePointer, deallocator: nil),
              buf.frameLength > 0 else { return }
        let host = time.pointee.mFlags.contains(.hostTimeValid)
            ? AVAudioTime.seconds(forHostTime: time.pointee.mHostTime)
            : AVAudioTime.seconds(forHostTime: mach_absolute_time())
        onAudio?(buf, host)
    }

    // Loa ra đổi (cắm AirPods, bắt đầu cuộc gọi...) → dựng lại tap
    private func installListener() {
        guard listener == nil else { return }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleRestart() }
        listener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)
    }

    private func removeListener() {
        guard let block = listener else { return }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)
        listener = nil
    }

    private func scheduleRestart() {
        restartWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            Log.write("tap: loa ra đổi → dựng lại")
            do { try self.start() } catch { Log.write("tap: dựng lại lỗi \(error.localizedDescription)") }
        }
        restartWork = w
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    private static func processObject(pid: pid_t) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var p = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                            UInt32(MemoryLayout<pid_t>.size), &p, &size, &obj)
        return st == noErr && obj != kAudioObjectUnknown ? obj : nil
    }
}
