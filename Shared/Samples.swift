import AudioToolbox
import CoreMedia
import Foundation

struct MediaTime: Codable {
    let value: Int64
    let scale: Int32

    init(_ time: CMTime) {
        value = time.value
        scale = time.isNumeric ? time.timescale : 0
    }

    var time: CMTime { scale > 0 ? CMTime(value: value, timescale: scale) : .invalid }
}

struct MediaSample: Codable {
    let timestamp: MediaTime
    let duration: MediaTime
    let count: Int
    let keyframe: Bool
    let bytes: Data

    init(_ sample: CMSampleBuffer, duration: CMTime? = nil, keyframe: Bool = false) throws {
        guard let block = sample.dataBuffer else { throw CameraError.invalidPacket }
        timestamp = MediaTime(sample.presentationTimeStamp)
        self.duration = MediaTime(duration ?? sample.duration)
        count = sample.numSamples
        self.keyframe = keyframe
        var bytes = Data(count: CMBlockBufferGetDataLength(block))
        let size = bytes.count
        guard size > 0, bytes.withUnsafeMutableBytes({
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
        }) == noErr else { throw CameraError.invalidPacket }
        self.bytes = bytes
    }

    func buffer(format: CMFormatDescription, bytesPerFrame: Int? = nil) throws -> CMSampleBuffer {
        guard timestamp.time.isNumeric, duration.time.isNumeric, duration.time > .zero,
              count > 0, count <= 16_384, !bytes.isEmpty else { throw CameraError.invalidPacket }
        let sampleSize: Int
        if let bytesPerFrame {
            guard bytesPerFrame > 0, bytes.count == count * bytesPerFrame else { throw CameraError.invalidPacket }
            sampleSize = bytesPerFrame
        } else {
            guard count == 1 else { throw CameraError.invalidPacket }
            sampleSize = bytes.count
        }

        var memory: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: 0,
            blockBufferOut: &memory
        ) == noErr, let memory, bytes.withUnsafeBytes({
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: memory, offsetIntoDestination: 0, dataLength: bytes.count)
        }) == noErr else { throw CameraError.invalidPacket }

        var result: CMSampleBuffer?
        var size = sampleSize
        var timing = CMSampleTimingInfo(
            duration: duration.time, presentationTimeStamp: timestamp.time, decodeTimeStamp: .invalid
        )
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: memory, formatDescription: format, sampleCount: count,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &result
        ) == noErr, let result else { throw CameraError.invalidPacket }

        if bytesPerFrame == nil && !keyframe {
            result.setSampleFlag(kCMSampleAttachmentKey_NotSync)
        }
        return result
    }
}

func sampleFlag(_ sample: CMSampleBuffer, _ flag: CFString) -> Bool {
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
    return attachments?.first?[flag as String] as? Bool ?? false
}

extension CMSampleBuffer {
    func setSampleFlag(_ flag: CFString) {
        guard let array = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: true),
              CFArrayGetCount(array) > 0 else { return }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(flag).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
}

struct VideoFormat: Codable {
    let parameterSets: [Data]
    let nalLength: Int32
    let width: Int32
    let height: Int32
    let sourceWidth: Int
    let sourceHeight: Int
    let camera: CameraFacing?
    let mirrored: Bool?
    let supportsRecordingState: Bool?
    let supportsDeviceOrientation: Bool?
    let supportsRemoteRecording: Bool?
    let supportsPowerSavingControl: Bool?

    init(_ format: CMFormatDescription, sourceWidth: Int, sourceHeight: Int, mode: CameraMode) throws {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        width = dimensions.width
        height = dimensions.height
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        camera = mode.camera
        mirrored = mode.mirrored
        supportsRecordingState = true
        supportsDeviceOrientation = true
        supportsRemoteRecording = true
        supportsPowerSavingControl = true
        var count = 0
        var nalLength: Int32 = 0
        guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLength
        ) == noErr, count > 0 else { throw CameraError.invalidPacket }
        self.nalLength = nalLength
        parameterSets = try (0..<count).map { index in
            var pointer: UnsafePointer<UInt8>?
            var length = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &length, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let pointer else { throw CameraError.invalidPacket }
            return Data(bytes: pointer, count: length)
        }
    }

    func description() throws -> CMFormatDescription {
        guard (3...16).contains(parameterSets.count), [1, 2, 4].contains(nalLength),
              parameterSets.allSatisfy({ (1...65_536).contains($0.count) }) else { throw CameraError.invalidPacket }
        let backing = parameterSets.map { $0 as NSData }
        let pointers = backing.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let lengths = backing.map(\.length)
        var format: CMFormatDescription?
        let status = withExtendedLifetime(backing) {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: lengths, nalUnitHeaderLength: nalLength, extensions: nil,
                formatDescriptionOut: &format
            )
        }
        guard status == noErr, let format, format.dimensions.width == width, format.dimensions.height == height
        else { throw CameraError.invalidPacket }
        return format
    }
}

struct AudioFormat: Codable {
    let rate: Int32
    let flags: UInt32
    let channels: UInt32
    let bits: UInt32
    let bytesPerFrame: UInt32

    init(_ format: CMFormatDescription) throws {
        guard let audio = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              audio.mFormatID == kAudioFormatLinearPCM,
              (8_000...96_000).contains(audio.mSampleRate), (1...2).contains(audio.mChannelsPerFrame),
              (1...8).contains(audio.mBytesPerFrame), audio.mFramesPerPacket == 1,
              audio.mChannelsPerFrame == 1 || audio.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        else { throw CameraError.message("iPhone 麦克风格式无法用于原型录制") }
        rate = Int32(audio.mSampleRate)
        flags = audio.mFormatFlags & ~kAudioFormatFlagIsNonInterleaved
        channels = audio.mChannelsPerFrame
        bits = audio.mBitsPerChannel
        bytesPerFrame = audio.mBytesPerFrame
    }

    func description() throws -> CMFormatDescription {
        guard (8_000...96_000).contains(rate), (1...2).contains(channels), (1...8).contains(bytesPerFrame),
              [16, 24, 32].contains(bits), bits * channels <= bytesPerFrame * 8 else {
            throw CameraError.invalidPacket
        }
        var description: CMFormatDescription?
        var spec = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels, mBitsPerChannel: bits, mReserved: 0
        )
        guard CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &spec, layoutSize: 0, layout: nil, magicCookieSize: 0,
            magicCookie: nil, extensions: nil, formatDescriptionOut: &description
        ) == noErr, let description else { throw CameraError.invalidPacket }
        return description
    }
}
