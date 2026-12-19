import Foundation
import AVFoundation

final class CameraSource: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "hang.camera", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private var currentInput: AVCaptureDeviceInput?
    private var configured = false

    var onFrame: ((CVPixelBuffer) -> Void)?
    var onStop: (() -> Void)?

    func start(uid: String) {
        queue.async { [self] in
            session.beginConfiguration()
            if !configured {
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: queue)
                if session.canAddOutput(output) { session.addOutput(output) }
                configured = true
            }
            if let i = currentInput { session.removeInput(i); currentInput = nil }
            let device = AVCaptureDevice(uniqueID: uid) ?? AVCaptureDevice.default(for: .video)
            if let d = device, let input = try? AVCaptureDeviceInput(device: d), session.canAddInput(input) {
                session.addInput(input)
                currentInput = input
                if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
                else { session.sessionPreset = .high }
            }
            session.commitConfiguration()
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
            onStop?()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = sampleBuffer.imageBuffer else { return }
        onFrame?(pb)
    }
}
