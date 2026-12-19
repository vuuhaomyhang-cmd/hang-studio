import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo

enum CaptureError: LocalizedError {
    case noDisplay
    case micUnavailable
    var errorDescription: String? {
        switch self {
        case .noDisplay: return "Không tìm thấy màn hình để quay."
        case .micUnavailable: return "Không mở được micro."
        }
    }
}

/// Quay màn hình + âm thanh trong máy bằng ScreenCaptureKit.
/// Toàn bộ cửa sổ của chính app (kể cả biểu tượng menu bar, màn đếm ngược) bị loại khỏi bản quay.
final class ScreenSource: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "hang.screen.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "hang.screen.audio", qos: .userInteractive)

    var onVideo: ((CVPixelBuffer) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onStopped: ((Error) -> Void)?

    func start(displayID: UInt32, layout: Layout, fps: Int) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw CaptureError.noDisplay
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let me = content.applications.filter { $0.processID == pid || ($0.bundleIdentifier == Bundle.main.bundleIdentifier && Bundle.main.bundleIdentifier != nil) }
        let filter: SCContentFilter
        if me.isEmpty {
            // Dự phòng: loại từng cửa sổ của app
            let myWindows = content.windows.filter { $0.owningApplication?.processID == pid }
            filter = SCContentFilter(display: display, excludingWindows: myWindows)
        } else {
            filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
        }

        let cfg = SCStreamConfiguration()
        cfg.width = Int(layout.capturePixelSize.width)
        cfg.height = Int(layout.capturePixelSize.height)
        cfg.sourceRect = layout.sourceRect
        cfg.scalesToFit = true
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = true
        cfg.queueDepth = 6
        cfg.capturesAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        cfg.excludesCurrentProcessAudio = true

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await s.startCapture()
        stream = s
    }

    func stop() async {
        if let s = stream {
            stream = nil
            try? await s.stopCapture()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            guard let atts = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = atts.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: raw), status == .complete,
                  let pb = sampleBuffer.imageBuffer else { return }
            onVideo?(pb)
        case .audio:
            onAudio?(sampleBuffer)
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        onStopped?(error)
    }
}
