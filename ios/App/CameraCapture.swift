import AVFoundation

enum CaptureError: LocalizedError {
    case noCamera
    case cannotAddInput
    case cannotAddOutput
    case formatNotSupported(Int32, Int32, Int)

    var errorDescription: String? {
        switch self {
        case .noCamera: return "Keine Rückkamera gefunden"
        case .cannotAddInput: return "Kamera kann nicht verwendet werden"
        case .cannotAddOutput: return "Videoausgabe kann nicht angelegt werden"
        case .formatNotSupported(let w, let h, let fps): return "\(w)×\(h) mit \(fps) fps wird von dieser Kamera nicht unterstützt"
        }
    }
}

/// Kamera-Aufnahme mit AVFoundation. Alle Methoden außer `onFrame` werden
/// von einer Hintergrund-Queue aufgerufen (startRunning blockiert).
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()

    private let queue = DispatchQueue(label: "camera.frames", qos: .userInteractive)
    private let lock = NSLock()
    private var frameHandler: ((CVPixelBuffer, CMTime) -> Void)?

    var onFrame: ((CVPixelBuffer, CMTime) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return frameHandler }
        set { lock.lock(); frameHandler = newValue; lock.unlock() }
    }

    func configure(width: Int32, height: Int32, fps: Int) throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CaptureError.noCamera
        }

        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.sessionPreset = .inputPriority

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw CaptureError.cannotAddInput
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw CaptureError.cannotAddOutput
        }
        session.addOutput(output)

        if let connection = output.connection(with: .video), connection.isVideoStabilizationSupported {
            // Stabilisierung puffert mehrere Bilder und kostet Latenz.
            connection.preferredVideoStabilizationMode = .off
        }
        session.commitConfiguration()

        guard let format = bestFormat(of: device, width: width, height: height, fps: fps) else {
            throw CaptureError.formatNotSupported(width, height, fps)
        }

        try device.lockForConfiguration()
        device.activeFormat = format
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = frameDuration
        device.activeVideoMaxFrameDuration = frameDuration
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        device.unlockForConfiguration()
    }

    func start() {
        if !session.isRunning { session.startRunning() }
    }

    func stop() {
        if session.isRunning { session.stopRunning() }
    }

    private func bestFormat(of device: AVCaptureDevice, width: Int32, height: Int32, fps: Int) -> AVCaptureDevice.Format? {
        let wanted: [FourCharCode] = [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        let candidates = device.formats.filter { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            return dimensions.width == width
                && dimensions.height == height
                && wanted.contains(subtype)
                && format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(fps) }
        }
        // 8-Bit Video-Range bevorzugen, dann das erste passende Format.
        return candidates.first { CMFormatDescriptionGetMediaSubType($0.formatDescription) == wanted[0] } ?? candidates.first
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let handler = onFrame, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        handler(pixelBuffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}
