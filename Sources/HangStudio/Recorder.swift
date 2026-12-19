import Foundation
import AVFoundation
import CoreMedia

/// Ghi file MP4: 1 track hình + 1 track tiếng đã trộn (+ 2 track riêng nếu bật).
final class Recorder: @unchecked Sendable {
    let url: URL
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let mixInput: AVAssetWriterInput
    private let sysInput: AVAssetWriterInput?
    private let micInput: AVAssetWriterInput?
    private let fps: Int

    private let lock = NSLock()
    private var _sessionStart: CMTime?
    private var lastVideoPTS = CMTime.invalid
    private var _videoFrames = 0
    private var _droppedFrames = 0
    private var _audioFrames: Int64 = 0
    private var finished = false
    /// Hàng đợi âm thanh chờ encoder sẵn sàng (chỉ dùng trên luồng âm thanh) — tránh mất tiếng khi input tạm bận
    private var pending: [ObjectIdentifier: [CMSampleBuffer]] = [:]
    let size: CGSize

    var videoFrames: Int { lock.withLock { _videoFrames } }
    var droppedFrames: Int { lock.withLock { _droppedFrames } }
    var audioFrames: Int64 { lock.withLock { _audioFrames } }

    var onSessionStart: ((CMTime) -> Void)?
    /// Bộ ghi hỏng giữa chừng (gọi 1 lần) → CaptureEngine mở file nối tiếp
    var onFailed: ((Error?) -> Void)?
    private var failReported = false

    private func checkFailed() -> Bool {
        guard writer.status == .failed else { return false }
        let first: Bool = lock.withLock { if failReported { return false }; failReported = true; return true }
        if first {
            Log.write("recorder: LỖI giữa chừng \(url.lastPathComponent) error=\(String(describing: writer.error))")
            onFailed?(writer.error)
        }
        return true
    }

    var sessionStart: CMTime? { lock.withLock { _sessionStart } }

    init(url: URL, size: CGSize, fps: Int, codec: VideoCodec, separateTracks: Bool) throws {
        self.url = url
        self.fps = fps
        self.size = size
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // Ghi theo đoạn 10 giây: lỡ app bị tắt đột ngột, phần đã quay vẫn mở được
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)

        let w = Int(size.width), h = Int(size.height)
        let factor = codec == .hevc ? 0.07 : 0.12
        let bitrate = Int(Double(w * h * fps) * factor)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
        ]
        if codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        let vSettings: [String: Any] = [
            AVVideoCodecKey: codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
        videoInput.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
        ])
        guard writer.canAdd(videoInput) else { throw NSError(domain: "HangStudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "Không tạo được track hình"]) }
        writer.add(videoInput)

        func audioInput(_ bitrate: Int) -> AVAssetWriterInput {
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: bitrate,
            ])
            i.expectsMediaDataInRealTime = true
            return i
        }
        mixInput = audioInput(192_000)
        writer.add(mixInput)
        if separateTracks {
            let s = audioInput(160_000), m = audioInput(160_000)
            s.marksOutputTrackAsEnabled = false
            m.marksOutputTrackAsEnabled = false
            s.languageCode = "und"; m.languageCode = "und"
            writer.add(s); writer.add(m)
            sysInput = s; micInput = m
            let group = AVAssetWriterInputGroup(inputs: [mixInput, s, m], defaultInput: mixInput)
            if writer.canAdd(group) { writer.add(group) }
        } else {
            sysInput = nil; micInput = nil
        }
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "HangStudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Không bắt đầu ghi được"])
        }
    }

    /// Gọi trên luồng ghép hình
    func appendVideo(_ pb: CVPixelBuffer, pts: CMTime) {
        if checkFailed() { return }
        guard writer.status == .writing else { return }
        var justStarted: CMTime?
        let skip: Bool = lock.withLock {
            if finished { return true }
            if _sessionStart == nil {
                writer.startSession(atSourceTime: pts)
                _sessionStart = pts
                justStarted = pts
            }
            return lastVideoPTS.isValid && pts <= lastVideoPTS
        }
        if let s = justStarted { onSessionStart?(s) }
        if skip { return }
        if videoInput.isReadyForMoreMediaData {
            if adaptor.append(pb, withPresentationTime: pts) {
                lock.withLock { _videoFrames += 1; lastVideoPTS = pts }
            }
        } else {
            lock.withLock { _droppedFrames += 1 }
        }
    }

    /// Gọi trên luồng âm thanh
    func appendAudio(_ chunk: AudioMixer.Chunk) {
        if checkFailed() { return }
        guard writer.status == .writing, let start = sessionStart, !lock.withLock({ finished }) else { return }
        let pts = CMTimeAdd(start, CMTime(value: chunk.start, timescale: 48000))
        func put(_ samples: [Float], _ input: AVAssetWriterInput?) {
            guard let input, let sb = AudioMixer.makeSampleBuffer(samples, channels: 2, pts: pts) else { return }
            pending[ObjectIdentifier(input), default: []].append(sb)
            drain(input)
        }
        put(chunk.mixed, mixInput)
        put(chunk.sys, sysInput)
        put(chunk.mic, micInput)
        lock.withLock { _audioFrames += Int64(chunk.frames) }
    }

    private func drain(_ input: AVAssetWriterInput) {
        let id = ObjectIdentifier(input)
        guard var q = pending[id] else { return }
        while let f = q.first, input.isReadyForMoreMediaData {
            if input.append(f) { q.removeFirst() } else { q.removeAll(); break }   // writer lỗi → bỏ
        }
        if q.count > 500 { q.removeFirst(q.count - 500) }   // ~10 giây, chặn phình bộ nhớ
        pending[id] = q
    }

    var lastVideoTime: CMTime { lock.withLock { lastVideoPTS } }

    func finish(_ completion: @escaping (Error?) -> Void) {
        let (already, last, started): (Bool, CMTime, Bool) = lock.withLock {
            let a = finished
            finished = true
            return (a, lastVideoPTS, _sessionStart != nil)
        }
        guard !already else { return }
        if writer.status != .writing {
            Log.write("recorder: finish khi status=\(writer.status.rawValue) error=\(String(describing: writer.error))")
            completion(writer.error)
            return
        }
        if !started {
            writer.cancelWriting()
            completion(NSError(domain: "HangStudio", code: 3, userInfo: [NSLocalizedDescriptionKey: "Chưa ghi được khung hình nào"]))
            return
        }
        // Xả nốt tiếng còn chờ trước khi đóng
        for input in [mixInput, sysInput, micInput].compactMap({ $0 }) { drain(input) }
        if last.isValid {
            writer.endSession(atSourceTime: CMTimeAdd(last, CMTime(value: 1, timescale: CMTimeScale(fps))))
        }
        videoInput.markAsFinished()
        mixInput.markAsFinished()
        sysInput?.markAsFinished()
        micInput?.markAsFinished()
        writer.finishWriting { [writer] in
            Log.write("recorder: finish status=\(writer.status.rawValue) error=\(String(describing: writer.error))")
            completion(writer.status == .completed ? nil : writer.error)
        }
    }

    /// Mốc cuối của video (khung cuối + 1 khung)
    var endTime: CMTime? {
        let l = lock.withLock { lastVideoPTS }
        return l.isValid ? CMTimeAdd(l, CMTime(value: 1, timescale: CMTimeScale(fps))) : nil
    }
}
