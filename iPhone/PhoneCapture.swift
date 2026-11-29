import AVFoundation
import VideoToolbox

final class PhoneCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let queue: DispatchQueue
    private let session = AVCaptureSession()
    private let video = AVCaptureVideoDataOutput()
    private let audio = AVCaptureAudioDataOutput()
    private let step = CMTime(value: 1, timescale: 30)
    private var cameraInput: AVCaptureDeviceInput?
    private var encoder: VTCompressionSession?
    private var transfer: VTPixelTransferSession?
    private var configuration: Configuration?
    private var native = (width: 0, height: 0)
    private var firstPTS = CMTime.invalid
    private var publishedVideo = false
    private var publishedAudio: AudioFormat?
    private var forceKeyframe = false
    private var notifications: [NSObjectProtocol] = []
    var send: ((Message) -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
        super.init()
        let center = NotificationCenter.default
        notifications = [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification].map { name in
            center.addObserver(forName: name, object: session, queue: nil) { [weak self] note in
                let reason = (note.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
                self?.queue.async { [weak self] in
                    self?.fail(reason ?? "iPhone 相机采集已中断，请重新连接")
                }
            }
        }
    }

    deinit {
        notifications.forEach(NotificationCenter.default.removeObserver)
    }

    func configure(_ config: Configuration) {
        stop(deactivateAudio: false)
        configuration = config
        do {
            try selectCamera(config.mode.camera)
            let mic = AVAudioSession.sharedInstance()
            try mic.setCategory(.record, mode: .videoRecording)
            try mic.setActive(true)
            if mic.maximumInputNumberOfChannels > 1 { try? mic.setPreferredInputNumberOfChannels(1) }
            try configureCamera(config.mode)
            try makeEncoder(config.mode)
            firstPTS = CMClockGetTime(CMClockGetHostTimeClock())
            session.startRunning()
            guard session.isRunning else { throw CameraError.message("无法启动 iPhone 相机") }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func selectCamera(_ facing: CameraFacing) throws {
        let position: AVCaptureDevice.Position = facing == .back ? .back : .front
        if cameraInput?.device.position == position { return }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            throw CameraError.message("找不到\(facing.label)相机")
        }
        let input = try AVCaptureDeviceInput(device: device)
        if let current = cameraInput {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            session.removeInput(current)
            guard session.canAddInput(input) else {
                session.addInput(current)
                throw CameraError.message("无法切换至\(facing.label)相机")
            }
            session.addInput(input)
        } else {
            try setUpSession(camera: input)
        }
        cameraInput = input
    }

    private func setUpSession(camera: AVCaptureDeviceInput) throws {
        guard let mic = AVCaptureDevice.default(for: .audio) else {
            throw CameraError.message("找不到麦克风")
        }
        let micInput = try AVCaptureDeviceInput(device: mic)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .inputPriority
        session.automaticallyConfiguresApplicationAudioSession = false
        guard session.canAddInput(camera), session.canAddInput(micInput),
              session.canAddOutput(video), session.canAddOutput(audio) else {
            throw CameraError.message("无法配置相机和麦克风")
        }
        session.addInput(camera)
        session.addInput(micInput)
        session.addOutput(video)
        session.addOutput(audio)
        // No requested width or height: keep the AVCaptureDevice format's native dimensions.
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        video.alwaysDiscardsLateVideoFrames = true
        video.setSampleBufferDelegate(self, queue: queue)
        audio.setSampleBufferDelegate(self, queue: queue)
    }

    private func configureCamera(_ mode: CameraMode) throws {
        guard let camera = cameraInput?.device, let connection = video.connection(with: .video) else {
            throw CameraError.message("找不到相机视频连接")
        }
        func format(_ resolution: Resolution) -> AVCaptureDevice.Format? {
            camera.formats.first {
                let dims = $0.formatDescription.dimensions
                return dims.width == resolution.width && dims.height == resolution.rawValue
                    && $0.formatDescription.mediaSubType.rawValue == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    && $0.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
            }
        }
        guard let format = format(mode.resolution) ?? (mode.resolution == .qhd ? format(.uhd) : nil) else {
            throw CameraError.message("\(mode.camera.label)相机未提供 \(mode.resolution.label)／30 帧所需的原生采集格式")
        }
        let dimensions = format.formatDescription.dimensions
        native = (Int(dimensions.width), Int(dimensions.height))
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        try camera.lockForConfiguration()
        defer { camera.unlockForConfiguration() }
        camera.activeFormat = format
        if camera.isFocusModeSupported(.continuousAutoFocus) {
            camera.focusMode = .continuousAutoFocus
        }
        camera.activeVideoMinFrameDuration = step
        camera.activeVideoMaxFrameDuration = step
        camera.automaticallyAdjustsVideoHDREnabled = false
        camera.isVideoHDREnabled = false
        if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mode.mirrored
        } else if mode.mirrored {
            throw CameraError.message("该相机无法开启左右镜像")
        }
        let orientation: AVCaptureVideoOrientation
        switch (mode.portrait, mode.reversedOrientation) {
        case (true, false): orientation = .portrait
        case (true, true): orientation = .portraitUpsideDown
        case (false, false): orientation = .landscapeRight
        case (false, true): orientation = .landscapeLeft
        }
        if #available(iOS 27.0, *) {
            let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
            let angle = coordinator.videoRotationAngleRelative(toDeviceOrientation: orientation)
            guard connection.isVideoRotationAngleSupported(angle) else {
                throw CameraError.message("该相机无法输出选定的画面方向")
            }
            connection.videoRotationAngle = angle
        } else if connection.isVideoOrientationSupported {
            connection.videoOrientation = orientation
        } else {
            throw CameraError.message("该相机无法输出选定的画面方向")
        }
    }

    private func makeEncoder(_ mode: CameraMode) throws {
        var session: VTCompressionSession?
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        try check(VTCompressionSessionCreate(
            allocator: nil, width: Int32(mode.width), height: Int32(mode.height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session
        ), "创建 HEVC 编码器")
        guard let session else { throw CameraError.message("无法创建 HEVC 编码器") }
        encoder = session
        let properties: [String: Any] = [
            kVTCompressionPropertyKey_RealTime as String: true,
            kVTCompressionPropertyKey_AllowFrameReordering as String: false,
            kVTCompressionPropertyKey_ExpectedFrameRate as String: 30,
            kVTCompressionPropertyKey_MaxKeyFrameInterval as String: 30,
            kVTCompressionPropertyKey_AverageBitRate as String: mode.resolution.bitrate,
            kVTCompressionPropertyKey_ProfileLevel as String: kVTProfileLevel_HEVC_Main_AutoLevel
        ]
        try check(VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary), "配置 HEVC 编码器")
        try check(VTCompressionSessionPrepareToEncodeFrames(session), "准备 HEVC 编码器")
        if native.width != mode.resolution.width {
            try check(VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer), "配置 1440p 缩放")
        }
    }

    func requestKeyframe() { forceKeyframe = true }

    func stop(deactivateAudio: Bool = true) {
        configuration = nil
        if session.isRunning { session.stopRunning() }
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
        encoder = nil
        transfer = nil
        publishedVideo = false
        publishedAudio = nil
        forceKeyframe = true
        if deactivateAudio, cameraInput != nil { try? AVAudioSession.sharedInstance().setActive(false) }
    }

    private func fail(_ reason: String) {
        guard let configuration else { return }
        send?(.failure(configuration.generation, reason))
        stop()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let config = configuration, sample.presentationTimeStamp >= firstPTS else { return }
        do {
            if output === video {
                try encode(sample, config: config)
            } else {
                try publishAudio(sample, generation: config.generation)
            }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func publishAudio(_ sample: CMSampleBuffer, generation: Int) throws {
        if publishedAudio == nil, let format = sample.formatDescription {
            let spec = try AudioFormat(format)
            publishedAudio = spec
            send?(.audioFormat(generation, spec))
        }
        guard let spec = publishedAudio else { return }
        let audio = try MediaSample(sample, duration: CMTime(value: 1, timescale: spec.rate))
        send?(.audio(generation, audio))
    }

    private func encode(_ sample: CMSampleBuffer, config: Configuration) throws {
        guard let encoder, let image = sample.imageBuffer else { return }
        let mode = config.mode
        let sourceWidth = mode.portrait ? native.height : native.width
        let sourceHeight = mode.portrait ? native.width : native.height
        guard CVPixelBufferGetWidth(image) == sourceWidth, CVPixelBufferGetHeight(image) == sourceHeight else {
            throw CameraError.message("实际相机尺寸与 \(mode.resolution.label) 采集配置不符")
        }
        var frame = image
        if let transfer {
            guard let pool = VTCompressionSessionGetPixelBufferPool(encoder) else {
                throw CameraError.message("无法创建 1440p 缩放缓冲区")
            }
            var scaled: CVPixelBuffer?
            try check(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &scaled), "分配 1440p 帧")
            guard let scaled else { throw CameraError.invalidPacket }
            try check(VTPixelTransferSessionTransferImage(transfer, from: image, to: scaled), "缩放 1440p 帧")
            frame = scaled
        }
        let options = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary : nil
        forceKeyframe = false
        try check(VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: frame, presentationTimeStamp: sample.presentationTimeStamp, duration: step,
            frameProperties: options, infoFlagsOut: nil
        ) { [weak self] status, _, encoded in
            guard let self else { return }
            queue.async { [weak self] in
                guard let self, configuration?.generation == config.generation else { return }
                do {
                    try check(status, "编码 HEVC 帧")
                    guard let encoded else { return }
                    if !publishedVideo, let format = encoded.formatDescription {
                        let spec = try VideoFormat(
                            format, sourceWidth: sourceWidth, sourceHeight: sourceHeight, mode: mode
                        )
                        send?(.videoFormat(config.generation, spec))
                        publishedVideo = true
                    }
                    let keyframe = !sampleFlag(encoded, kCMSampleAttachmentKey_NotSync)
                    let frame = try MediaSample(encoded, duration: step, keyframe: keyframe)
                    send?(.video(config.generation, frame))
                } catch {
                    fail(error.localizedDescription)
                }
            }
        }, "提交 HEVC 帧")
    }

    private func check(_ status: OSStatus, _ action: String) throws {
        guard status == noErr else { throw CameraError.message("\(action)失败（\(status)）") }
    }
}
