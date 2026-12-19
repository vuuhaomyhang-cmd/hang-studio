import Foundation
import AVFoundation
import AudioToolbox
import Accelerate
import CoreMedia

/// Thu micro bằng AVAudioEngine: chọn đúng thiết bị, có lọc tiếng vọng (voice processing),
/// trả về mẫu 48 kHz mono kèm mốc thời gian host clock.
final class MicSource: @unchecked Sendable {
    private var engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var monoFormat: AVAudioFormat?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
    private let lock = NSLock()
    private var _lastHost: Double = 0

    var onAudio: ((UnsafePointer<Float>, Int, Double) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onConfigChange: (() -> Void)?

    private(set) var running = false
    private var startedAt = Date.distantPast
    private var gotFirst = false
    private(set) var echoCancelActive = false
    private var observer: NSObjectProtocol?

    var lastBufferHost: Double { lock.withLock { _lastHost } }

    func start(uid: String, echoCancel: Bool) throws {
        stop()
        engine = AVAudioEngine()
        let input = engine.inputNode

        echoCancelActive = false
        let devID = uid.isEmpty ? nil : Devices.audioDeviceID(forUID: uid)
        let isDefault = devID == nil || devID == Devices.defaultInputDeviceID()

        if echoCancel && isDefault {
            // Lọc tiếng vọng dùng bộ xử lý giọng nói của macOS: chạy trên micro mặc định của máy
            do {
                try input.setVoiceProcessingEnabled(true)
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
                echoCancelActive = true
            } catch {
                Log.write("mic: không bật được voice processing \(error)")
            }
        }
        if !echoCancelActive, let devID, let au = input.audioUnit {
            // Không lọc tiếng vọng: chọn đúng micro, và KHÔNG nối đường ra loa
            // (đường vào và đường ra dùng chung 1 khối âm thanh; nối loa sẽ làm hỏng khi micro khác loa)
            var dev = devID
            let st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
            if st != noErr {
                Log.write("mic: chọn thiết bị lỗi \(st)")
                throw CaptureError.micUnavailable   // thiết bị đang đổi (vd. vừa cắm AirPods) → để AppModel thử lại
            }
        }

        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            Log.write("mic: định dạng không hợp lệ \(fmt)")
            throw CaptureError.micUnavailable
        }

        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fmt.sampleRate, channels: 1, interleaved: false)!
        monoFormat = mono
        converter = fmt.sampleRate == 48000 ? nil : AVAudioConverter(from: mono, to: outFormat)

        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, when in
            self?.handle(buf, when: when)
        }
        if echoCancelActive {
            // Voice processing cần đường ra chạy; tắt tiếng để micro không phát ra loa
            engine.mainMixerNode.outputVolume = 0
        }
        engine.prepare()
        do { try engine.start() } catch {
            Log.write("mic: engine.start lỗi (vp=\(echoCancelActive)) \(error)")
            if echoCancelActive {
                // Lọc tiếng vọng không chạy được trên cấu hình loa/micro này → thu micro bình thường
                try start(uid: uid, echoCancel: false)
                return
            }
            throw error
        }
        running = true
        startedAt = Date()
        gotFirst = false
        Log.write("mic: chạy uid=\(uid) vp=\(echoCancelActive) fmt=\(fmt)")

        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            Log.write("mic: config change, engine running=\(self.engine.isRunning)")
            // Bỏ qua thay đổi do chính việc chọn thiết bị gây ra lúc vừa khởi động
            if Date().timeIntervalSince(self.startedAt) < 1.5 && self.engine.isRunning { return }
            self.onConfigChange?()
        }
    }

    func stop() {
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        if running {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            running = false
        }
    }

    private func handle(_ buf: AVAudioPCMBuffer, when: AVAudioTime) {
        guard let ch = buf.floatChannelData, let mono = monoFormat else { return }
        let n = Int(buf.frameLength)
        guard n > 0 else { return }
        if !gotFirst { gotFirst = true; Log.write("mic: nhận buffer đầu tiên, \(n) mẫu") }

        var peak: Float = 0
        vDSP_maxmgv(ch[0], 1, &peak, vDSP_Length(n))
        onLevel?(peak)

        let host = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime)
                                        : CMClockGetTime(CMClockGetHostTimeClock()).seconds
        lock.withLock { _lastHost = host }

        // Lấy kênh 0 (micro là mono; voice processing có thể trả nhiều kênh)
        let stride = buf.format.isInterleaved ? Int(buf.format.channelCount) : 1
        guard let m = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(n)) else { return }
        m.frameLength = AVAudioFrameCount(n)
        let dst = m.floatChannelData![0]
        if stride == 1 {
            dst.update(from: ch[0], count: n)
        } else {
            for i in 0..<n { dst[i] = ch[0][i * stride] }
        }

        if let conv = converter {
            let cap = AVAudioFrameCount(Double(n) * 48000 / mono.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
            var fed = false
            var err: NSError?
            conv.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return m
            }
            if out.frameLength > 0 {
                onAudio?(out.floatChannelData![0], Int(out.frameLength), host)
            }
        } else {
            onAudio?(dst, n, host)
        }
    }
}
