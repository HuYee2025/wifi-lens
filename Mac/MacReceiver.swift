import AVFoundation
import AudioToolbox
import Network
import OSLog

enum ReceiverEvent {
    case status(String)
    case preview(Bool)
    case source(String)
    case microphoneLevel(Double)
    case deviceOrientation(CameraOrientation)
    case recordingCommand(RecordingCommand)
    case cameraSelection(CameraFacing)
    case recordingStarted(ContinuousClock.Instant)
    case recordingStopped(ContinuousClock.Instant)
    case finished(Result<URL, Error>)
}

final class MacReceiver {
    let display = AVSampleBufferDisplayLayer()
    var onEvent: ((ReceiverEvent) -> Void)?

    private let log = Logger(subsystem: "art.huyee.PhoneCameraMac", category: "capture")
    private let queue = DispatchQueue(label: "art.huyee.phonecamera.receive")
    private var listener: NWListener?
    private var wire: Wire?
    private var configuration = Configuration(mode: CameraMode(), generation: 1)
    private var videoFormat: CMFormatDescription?
    private var canSendRecordingState = false
    private var supportsRemoteRecording = false
    private var supportsPowerSavingControl = false
    private var powerSaving = true
    private var requestedDeviceOrientation = false
    private var audioFormat: (AudioFormat, CMFormatDescription)?
    private var gotVideo = false
    private var gotAudio = false
    private var microphonePeak = 0.0
    private var nextMeterUpdate = ContinuousClock.now
    private var needsPreviewKeyframe = true
    private var recorder: MovieRecorder?

    func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            do {
                let listener = try NWListener(using: Wire.wifi())
                self.listener = listener
                listener.service = NWListener.Service(
                    name: Host.current().localizedName ?? "Mac", type: Wire.service
                )
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        onEvent?(.status("等待 iPhone 连接"))
                    case let .failed(error), let .waiting(error):
                        onEvent?(.status("Wi-Fi：\(error.localizedDescription)"))
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                listener.start(queue: queue)
            } catch {
                onEvent?(.status(error.localizedDescription))
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        guard wire == nil else { return connection.cancel() }
        let wire = Wire(connection, queue: queue)
        self.wire = wire
        requestedDeviceOrientation = false
        supportsRemoteRecording = false
        supportsPowerSavingControl = false
        wire.onReady = { [weak self] in
            guard let self else { return }
            log.info("iPhone connected over Wi-Fi")
            publishConfiguration()
        }
        wire.onMessage = { [weak self] in try self?.receive($0) }
        wire.onEnd = { [weak self] reason in
            guard let self else { return }
            self.wire = nil
            stopRecording()
            clearMedia()
            onEvent?(.status(reason ?? "iPhone 已断开"))
        }
        wire.start()
    }

    func changeMode(_ mode: CameraMode) {
        queue.async { [self] in
            guard recorder == nil, configuration.mode != mode else { return }
            configuration = Configuration(mode: mode, generation: configuration.generation + 1)
            if wire != nil { publishConfiguration() }
        }
    }

    private func publishConfiguration() {
        clearMedia()
        onEvent?(.status("正在准备 iPhone 相机…"))
        var outgoing = configuration
        outgoing.supportsRemoteRecording = true
        outgoing.supportsCameraSelection = true
        outgoing.powerSaving = powerSaving
        wire?.send(.configure(outgoing))
    }

    func setPowerSaving(_ enabled: Bool) {
        queue.async { [self] in
            powerSaving = enabled
            if supportsPowerSavingControl { wire?.send(.powerSaving(enabled)) }
        }
    }

    private func clearMedia() {
        videoFormat = nil
        canSendRecordingState = false
        audioFormat = nil
        gotVideo = false
        gotAudio = false
        microphonePeak = 0
        nextMeterUpdate = .now
        onEvent?(.microphoneLevel(-60))
        needsPreviewKeyframe = true
        display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        onEvent?(.preview(false))
        onEvent?(.source(""))
    }

    private func receive(_ message: Message) throws {
        let generation = configuration.generation
        switch message {
        case let .videoFormat(id, format) where id == generation:
            let mode = configuration.mode
            guard (format.camera ?? .back) == mode.camera else {
                throw CameraError.message(format.camera == nil
                    ? "请更新 iPhone 上的「WiFi 镜头」以使用前置相机"
                    : "iPhone 返回的相机与所选相机不符")
            }
            guard (format.mirrored ?? false) == mode.mirrored else {
                throw CameraError.message(format.mirrored == nil
                    ? "请更新 iPhone 上的「WiFi 镜头」以使用左右镜像"
                    : "iPhone 返回的镜像状态与所选设置不符")
            }
            let expectedSource: [CameraMode] = mode.resolution == .qhd
                ? [mode, CameraMode(resolution: .uhd, portrait: mode.portrait)] : [mode]
            guard videoFormat == nil, format.width == mode.width, format.height == mode.height,
                  expectedSource.contains(where: { $0.width == format.sourceWidth && $0.height == format.sourceHeight }) else {
                throw CameraError.invalidPacket
            }
            videoFormat = try format.description()
            canSendRecordingState = format.supportsRecordingState == true
            supportsRemoteRecording = format.supportsRemoteRecording == true
            supportsPowerSavingControl = format.supportsPowerSavingControl == true
            if supportsPowerSavingControl { wire?.send(.powerSaving(powerSaving)) }
            let source = "\(mode.camera.label)采集 \(format.sourceWidth) × \(format.sourceHeight)"
            log.info("\(source, privacy: .public), encoded \(mode.dimensions, privacy: .public)")
            onEvent?(.source(source))
            if format.supportsDeviceOrientation == true, !requestedDeviceOrientation {
                requestedDeviceOrientation = true
                wire?.send(.requestOrientation)
            }
        case let .deviceOrientation(orientation):
            if requestedDeviceOrientation { onEvent?(.deviceOrientation(orientation)) }
        case let .recordingCommand(command):
            if supportsRemoteRecording { onEvent?(.recordingCommand(command)) }
        case let .cameraSelection(facing):
            onEvent?(.cameraSelection(facing))
        case let .audioFormat(id, spec) where id == generation:
            guard audioFormat == nil else { throw CameraError.invalidPacket }
            audioFormat = (spec, try spec.description())
        case let .video(id, packet) where id == generation:
            guard let format = videoFormat else { throw CameraError.invalidPacket }
            let sample = try packet.buffer(format: format)
            preview(sample, keyframe: packet.keyframe)
            if !gotVideo, packet.keyframe {
                gotVideo = true
                readyIfComplete()
            }
            do {
                if try recorder?.appendVideo(sample, keyframe: packet.keyframe) == true {
                    onEvent?(.recordingStarted(.now))
                    if canSendRecordingState { wire?.send(.recordingState(true)) }
                }
            } catch { recordingFailed(error) }
        case let .audio(id, packet) where id == generation:
            guard let (spec, format) = audioFormat else { throw CameraError.invalidPacket }
            let sample = try packet.buffer(format: format, bytesPerFrame: Int(spec.bytesPerFrame))
            updateMicrophoneMeter(packet.bytes, format: spec)
            if !gotAudio {
                gotAudio = true
                readyIfComplete()
            }
            do { try recorder?.appendAudio(sample) }
            catch { recordingFailed(error) }
        case let .failure(id, reason) where id == generation:
            stopRecording()
            clearMedia()
            onEvent?(.status(reason))
        case .configure, .keyframe, .recordingState, .recordingControl, .powerSaving, .requestOrientation:
            throw CameraError.invalidPacket
        default:
            break
        }
    }

    func sendRecordingControl(_ state: RecordingControlState, error: String?) {
        queue.async { [self] in
            if supportsRemoteRecording { wire?.send(.recordingControl(state, error)) }
        }
    }

    private func updateMicrophoneMeter(_ bytes: Data, format: AudioFormat) {
        microphonePeak = max(microphonePeak, format.peakAmplitude(in: bytes))
        let now = ContinuousClock.now
        guard now >= nextMeterUpdate else { return }
        let db = 20 * log10(max(microphonePeak, 0.001))
        onEvent?(.microphoneLevel(min(0, db)))
        microphonePeak *= 0.55
        nextMeterUpdate = now.advanced(by: .milliseconds(70))
    }

    private func readyIfComplete() {
        guard gotVideo, gotAudio else { return }
        onEvent?(.status("iPhone 已连接 · Wi-Fi"))
        onEvent?(.preview(true))
    }

    private func preview(_ sample: CMSampleBuffer, keyframe: Bool) {
        let renderer = display.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding || !renderer.isReadyForMoreMediaData {
            needsPreviewKeyframe = true
        }
        if needsPreviewKeyframe {
            guard keyframe else { return }
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
            needsPreviewKeyframe = false
        }
        sample.setSampleFlag(kCMSampleAttachmentKey_DisplayImmediately)
        renderer.enqueue(sample)
    }

    func record(folderPath: String) {
        queue.async { [self] in
            guard recorder == nil, let videoFormat, let audioFormat = audioFormat?.1, gotVideo, gotAudio else {
                onEvent?(.finished(.failure(CameraError.message("请等待相机与麦克风连接"))))
                return
            }
            do {
                recorder = try MovieRecorder(
                    mode: configuration.mode, videoFormat: videoFormat, audioFormat: audioFormat, folderPath: folderPath
                )
                wire?.send(.keyframe)
            } catch {
                recordingFailed(error)
            }
        }
    }

    func stop() { queue.async { [self] in stopRecording() } }

    private func stopRecording() {
        guard let recorder else { return }
        self.recorder = nil
        if canSendRecordingState { wire?.send(.recordingState(false)) }
        onEvent?(.recordingStopped(.now))
        recorder.finish { [weak self] in self?.onEvent?(.finished($0)) }
    }

    private func recordingFailed(_ error: Error) {
        let failedRecorder = recorder
        recorder = nil
        failedRecorder?.discard()
        if failedRecorder != nil, canSendRecordingState { wire?.send(.recordingState(false)) }
        onEvent?(.finished(.failure(error)))
    }
}

private extension AudioFormat {
    func peakAmplitude(in bytes: Data) -> Double {
        guard channels > 0, bytesPerFrame.isMultiple(of: channels) else { return 0 }
        let width = Int(bytesPerFrame / channels)
        guard (2...4).contains(width),
              bytes.count.isMultiple(of: width), (16...32).contains(bits), bits <= width * 8 else { return 0 }

        let float = flags & kAudioFormatFlagIsFloat != 0
        let signed = flags & kAudioFormatFlagIsSignedInteger != 0
        let bigEndian = flags & kAudioFormatFlagIsBigEndian != 0
        let shift = flags & kAudioFormatFlagIsAlignedHigh != 0 ? width * 8 - Int(bits) : 0
        let midpoint = Int64(1) << (Int(bits) - 1)
        let mask = 2 * midpoint - 1
        let fraction = Int((flags & kLinearPCMFormatFlagsSampleFractionMask) >> kLinearPCMFormatFlagsSampleFractionShift)
        let scale = fraction > 0 && fraction < Int(bits) ? Double(Int64(1) << fraction) : Double(midpoint)
        if float && (bits != 32 || width != 4) { return 0 }

        return bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var peak = 0.0
            for offset in stride(from: 0, to: buffer.count, by: width) {
                var word: UInt32 = 0
                for byte in 0..<width {
                    let index = offset + (bigEndian ? byte : width - 1 - byte)
                    word = (word << 8) | UInt32(buffer[index])
                }
                if float {
                    let sample = Double(Float(bitPattern: word))
                    if sample.isFinite { peak = max(peak, abs(sample)) }
                } else {
                    let value = Int64(word >> shift) & mask
                    let centered = signed ? (value < midpoint ? value : value - 2 * midpoint) : value - midpoint
                    peak = max(peak, Double(abs(centered)) / scale)
                }
            }
            return peak
        }
    }
}
