import AVFoundation

final class MovieRecorder {
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let url: URL
    private let temporary: URL
    private var start = CMTime.invalid
    private var videoEnd = CMTime.invalid
    private var audioEnd = CMTime.invalid

    init(mode: CameraMode, videoFormat: CMFormatDescription, audioFormat: CMFormatDescription, folderPath: String) throws {
        let folder = try Self.prepareFolder(for: folderPath)
        let stamp = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current)
            .year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "-")
        let direction = mode.portrait ? "竖屏" : "横屏"
        let token = String(UUID().uuidString.prefix(6))
        url = folder.appendingPathComponent("\(stamp)-\(mode.resolution.label)-\(direction)-\(token).mov")
        temporary = folder.appendingPathComponent(".\(token).partial.mov")
        writer = try AVAssetWriter(outputURL: temporary, fileType: .mov)
        guard let audioSpec = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)?.pointee else {
            throw CameraError.invalidPacket
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        audio = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: audioSpec.mSampleRate,
                AVNumberOfChannelsKey: audioSpec.mChannelsPerFrame,
                AVEncoderBitRateKey: 128_000
            ],
            sourceFormatHint: audioFormat
        )
        video.expectsMediaDataInRealTime = true
        audio.expectsMediaDataInRealTime = true
        guard writer.canAdd(video), writer.canAdd(audio) else {
            throw CameraError.message("无法添加 HEVC 视频和 AAC 音轨")
        }
        writer.add(video)
        writer.add(audio)
    }

    static func folder(for path: String) -> URL {
        if !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true) }
        return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("手机摄像头", isDirectory: true)
    }

    static func prepareFolder(for path: String) throws -> URL {
        let folder = folder(for: path).resolvingSymlinksInPath()
        let files = FileManager.default
        if path.isEmpty { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .volumeIsLocalKey, .isUbiquitousItemKey]),
              values.isDirectory == true else {
            throw CameraError.message("录像目录不可用，请重新选择保存位置")
        }
        guard values.volumeIsLocal == true, values.isUbiquitousItem != true else {
            throw CameraError.message("请选择 Mac 上的本地文件夹")
        }
        guard files.isWritableFile(atPath: folder.path) else {
            throw CameraError.message("录像目录无法写入，请选择其他文件夹")
        }
        return folder
    }

    // Begin on an independently decodable frame. Both tracks retain the iPhone's capture clock.
    func appendVideo(_ sample: CMSampleBuffer, keyframe: Bool) throws -> Bool {
        let pts = sample.presentationTimeStamp
        let starting = !start.isValid
        if starting {
            guard keyframe else { return false }
            guard writer.startWriting() else { throw writer.error ?? CameraError.message("无法开始写入录像") }
            writer.startSession(atSourceTime: pts)
            start = pts
        }
        try append(sample, to: video)
        videoEnd = pts + sample.duration
        return starting
    }

    func appendAudio(_ sample: CMSampleBuffer) throws {
        guard start.isValid, sample.presentationTimeStamp >= start else { return }
        try append(sample, to: audio)
        audioEnd = sample.presentationTimeStamp + sample.duration
    }

    private func append(_ sample: CMSampleBuffer, to input: AVAssetWriterInput) throws {
        guard input.isReadyForMoreMediaData, input.append(sample) else {
            throw writer.error ?? CameraError.message("写入速度跟不上音视频")
        }
    }

    func finish(_ completion: @escaping (Result<URL, Error>) -> Void) {
        guard videoEnd.isValid, audioEnd.isValid else {
            discard()
            return completion(.failure(CameraError.message("录像未收到完整的画面和声音")))
        }
        writer.endSession(atSourceTime: min(videoEnd, audioEnd))
        video.markAsFinished()
        audio.markAsFinished()
        writer.finishWriting { [self] in
            do {
                guard writer.status == .completed else {
                    throw writer.error ?? CameraError.message("录像写入失败")
                }
                try FileManager.default.moveItem(at: temporary, to: url)
                completion(.success(url))
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                completion(.failure(error))
            }
        }
    }

    func discard() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: temporary)
    }
}
