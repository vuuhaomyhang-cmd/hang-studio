import Foundation
import AVFoundation
import CoreMedia

/// Trộn 2 nguồn âm thanh (0 = trong máy, 1 = micro) theo cùng một trục thời gian host clock.
/// Mỗi nguồn ghi vào vòng đệm theo đúng vị trí mẫu tính từ mốc bắt đầu quay,
/// nên hai chiều luôn khớp nhau và khớp hình.
final class AudioMixer: @unchecked Sendable {
    static let rate = 48000.0
    private let N = 48000 * 4               // 4 giây vòng đệm
    private var rings: [UnsafeMutablePointer<Float>]  // stereo xen kẽ
    private var next: [Int64?] = [nil, nil]
    private var readPos: Int64 = 0
    private var t0: Double?
    private let lock = NSLock()

    private var _gains: (Float, Float) = (1, 1)
    private var _framesIn: [Int64] = [0, 0]
    private var _peaks: [Float] = [0, 0]
    var gains: (Float, Float) {
        get { lock.withLock { _gains } }
        set { lock.withLock { _gains = newValue } }
    }
    var framesIn: [Int64] { lock.withLock { _framesIn } }
    var peaks: [Float] { lock.withLock { _peaks } }

    init() {
        rings = (0..<2).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: 48000 * 4 * 2)
            p.initialize(repeating: 0, count: 48000 * 4 * 2)
            return p
        }
    }

    deinit { rings.forEach { $0.deallocate() } }

    func begin(t0: Double) {
        lock.withLock {
            for r in rings { r.update(repeating: 0, count: N * 2) }
            next = [nil, nil]
            readPos = 0
            _framesIn = [0, 0]
            _peaks = [0, 0]
            self.t0 = t0
        }
    }

    func end() { lock.withLock { t0 = nil } }

    var isActive: Bool { lock.withLock { t0 != nil } }

    func write(source s: Int, left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, host: Double) {
        lock.lock(); defer { lock.unlock() }
        guard let t0 else { return }
        var idx = Int64(((host - t0) * AudioMixer.rate).rounded())
        if let nx = next[s], abs(idx - nx) < 1200 { idx = nx }   // giữ liền mạch, tránh tiếng lách tách
        next[s] = idx + Int64(count)
        var start = 0
        if idx < readPos {
            start = Int(readPos - idx)
            if start >= count { return }
        }
        let ring = rings[s]
        var pk = _peaks[s]
        for i in start..<count {
            let f = idx + Int64(i)
            if f >= readPos + Int64(N) { break }
            let p = Int(f % Int64(N)) * 2
            ring[p] = left[i]
            ring[p + 1] = right[i]
            pk = max(pk, abs(left[i]), abs(right[i]))
        }
        _peaks[s] = pk
        _framesIn[s] += Int64(count - start)
    }

    struct Chunk {
        var start: Int64
        var mixed: [Float]
        var sys: [Float]
        var mic: [Float]
        var frames: Int { mixed.count / 2 }
    }

    /// Lấy toàn bộ mẫu tới thời điểm host đã cho (thiếu thì chèn im lặng)
    func mix(upTo host: Double) -> Chunk? {
        lock.lock(); defer { lock.unlock() }
        guard let t0 else { return nil }
        let target = Int64(((host - t0) * AudioMixer.rate).rounded())
        guard target > readPos else { return nil }
        let count = Int(min(target - readPos, Int64(N)))
        var mixed = [Float](repeating: 0, count: count * 2)
        var sys = [Float](repeating: 0, count: count * 2)
        var mic = [Float](repeating: 0, count: count * 2)
        let (g0, g1) = _gains
        let r0 = rings[0], r1 = rings[1]
        for i in 0..<count {
            let p = Int((readPos + Int64(i)) % Int64(N)) * 2
            for c in 0..<2 {
                let a = r0[p + c] * g0
                let b = r1[p + c] * g1
                sys[i * 2 + c] = a
                mic[i * 2 + c] = b
                mixed[i * 2 + c] = max(-1, min(1, a + b))
                r0[p + c] = 0
                r1[p + c] = 0
            }
        }
        let start = readPos
        readPos += Int64(count)
        return Chunk(start: start, mixed: mixed, sys: sys, mic: mic)
    }

    // MARK: - Tiện ích chuyển đổi

    /// CMSampleBuffer âm thanh (từ ScreenCaptureKit) → AVAudioPCMBuffer
    static func pcmBuffer(from sb: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let fd = sb.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd),
              let format = AVAudioFormat(streamDescription: asbd) else { return nil }
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        buf.frameLength = AVAudioFrameCount(frames)
        let st = CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames), into: buf.mutableAudioBufferList)
        return st == noErr ? buf : nil
    }

    static func makeSampleBuffer(_ samples: [Float], channels: Int, pts: CMTime) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1,
                                               mBytesPerFrame: UInt32(4 * channels), mChannelsPerFrame: UInt32(channels),
                                               mBitsPerChannel: 32, mReserved: 0)
        var fmt: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                             formatDescriptionOut: &fmt) == noErr, let fmt else { return nil }
        let bytes = samples.count * 4
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: bytes,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        let ok = samples.withUnsafeBytes { raw -> Bool in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) == noErr
        }
        guard ok else { return nil }
        var sb: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
                                                                   formatDescription: fmt, sampleCount: samples.count / channels,
                                                                   presentationTimeStamp: pts, packetDescriptions: nil,
                                                                   sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }
}

/// Chuyển âm thanh trong máy về 48 kHz stereo float không xen kẽ
final class SystemAudioConverter {
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!

    /// Trả về (trái, phải, số mẫu) — con trỏ chỉ dùng trong closure
    func process(_ buf: AVAudioPCMBuffer, _ body: (UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void) {
        let f = buf.format
        let n = Int(buf.frameLength)
        guard n > 0 else { return }
        if f.commonFormat == .pcmFormatFloat32, f.sampleRate == 48000, !f.isInterleaved, let ch = buf.floatChannelData {
            let l = ch[0]
            let r = f.channelCount > 1 ? ch[1] : ch[0]
            body(l, r, n)
            return
        }
        if inFormat == nil || inFormat! != f {
            inFormat = f
            let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                       channels: f.channelCount >= 2 ? 2 : 1, interleaved: false)!
            converter = AVAudioConverter(from: f, to: target)
        }
        guard let conv = converter else { return }
        let cap = AVAudioFrameCount(Double(n) * 48000 / f.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: conv.outputFormat, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard out.frameLength > 0, let ch = out.floatChannelData else { return }
        let r = out.format.channelCount > 1 ? ch[1] : ch[0]
        body(ch[0], r, Int(out.frameLength))
        _ = outFormat
    }
}
