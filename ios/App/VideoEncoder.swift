import Foundation
import VideoToolbox

enum EncoderError: LocalizedError {
    case createFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .createFailed(let status): return "Encoder konnte nicht gestartet werden (\(status))"
        }
    }
}

/// Hardware-Encoder (VideoToolbox), eingestellt auf möglichst wenig Latenz:
/// Echtzeit, keine B-Frames, Low-Latency-Ratensteuerung wo verfügbar.
final class VideoEncoder {
    struct Config {
        var width: Int32
        var height: Int32
        var fps: Int
        var bitrate: Int
        var codec: TSMuxer.Codec
    }

    /// Access Unit im Annex-B-Format, Zeitstempel, Keyframe ja/nein.
    var onEncoded: (([UInt8], CMTime, Bool) -> Void)?

    let config: Config
    private(set) var lowLatency = false

    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var keyframeRequested = true

    init(config: Config) throws {
        self.config = config
        let codecType = config.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264

        var created: VTCompressionSession?
        let lowLatencySpec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: config.width,
            height: config.height,
            codecType: codecType,
            encoderSpecification: lowLatencySpec,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created)
        lowLatency = status == noErr

        if status != noErr {
            created = nil
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: config.width,
                height: config.height,
                codecType: codecType,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &created)
        }
        guard status == noErr, let session = created else { throw EncoderError.createFailed(status) }
        self.session = session

        let profile = config.codec == .hevc
            ? kVTProfileLevel_HEVC_Main_AutoLevel
            : kVTProfileLevel_H264_ConstrainedHigh_AutoLevel
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, profile)
        set(kVTCompressionPropertyKey_AverageBitRate, config.bitrate as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, config.fps as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, config.fps as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 1 as CFNumber)

        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit {
        invalidate()
    }

    /// Nächstes Bild als Keyframe kodieren (z. B. wenn sich OBS neu verbindet).
    func requestKeyframe() {
        lock.lock()
        keyframeRequested = true
        lock.unlock()
    }

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard let session else { return }

        lock.lock()
        let forceKeyframe = keyframeRequested
        keyframeRequested = false
        lock.unlock()

        let properties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil

        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer, let self else { return }
            self.handle(sampleBuffer)
        }
    }

    func invalidate() {
        guard let session else { return }
        self.session = nil
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }

    // MARK: - Ausgabe

    private func set(_ key: CFString, _ value: CFTypeRef?) {
        guard let session, let value else { return }
        // Nicht jede Eigenschaft gibt es in jedem Modus; Fehler sind hier unkritisch.
        _ = VTSessionSetProperty(session, key: key, value: value)
    }

    private func handle(_ sampleBuffer: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var accessUnit: [UInt8] = []

        // Access Unit Delimiter
        accessUnit += startCode
        accessUnit += config.codec == .hevc ? [0x46, 0x01, 0x50] : [0x09, 0xF0]

        var nalLengthSize = 4
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let (sets, lengthSize) = parameterSets(of: format)
            nalLengthSize = lengthSize
            for set in sets {
                accessUnit += startCode
                accessUnit += set
            }
        }

        let length = CMBlockBufferGetDataLength(block)
        var data = [UInt8](repeating: 0, count: length)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &data) == kCMBlockBufferNoErr else { return }

        // AVCC/HVCC (Längenpräfix) -> Annex B (Startcodes)
        var offset = 0
        while offset + nalLengthSize <= data.count {
            var nalLength = 0
            for i in 0..<nalLengthSize {
                nalLength = (nalLength << 8) | Int(data[offset + i])
            }
            offset += nalLengthSize
            guard nalLength > 0, offset + nalLength <= data.count else { break }
            accessUnit += startCode
            accessUnit += data[offset..<(offset + nalLength)]
            offset += nalLength
        }

        onEncoded?(accessUnit, CMSampleBufferGetPresentationTimeStamp(sampleBuffer), isKeyframe)
    }

    private func parameterSets(of format: CMFormatDescription) -> ([[UInt8]], Int) {
        var count = 0
        var headerLength: Int32 = 4
        var sets: [[UInt8]] = []

        if config.codec == .hevc {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if status == noErr, let pointer {
                    sets.append(Array(UnsafeBufferPointer(start: pointer, count: size)))
                }
            }
        } else {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if status == noErr, let pointer {
                    sets.append(Array(UnsafeBufferPointer(start: pointer, count: size)))
                }
            }
        }
        return (sets, Int(headerLength))
    }
}
