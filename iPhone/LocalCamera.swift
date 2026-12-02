import AVFoundation
import Observation
import Photos
import UIKit

@MainActor @Observable
final class LocalCamera {
    enum Phase: Equatable {
        case idle, countdown(Int), starting, recording(Date), saving
    }

    private(set) var phase = Phase.idle
    private(set) var facing = CameraFacing.back
    private(set) var isReady = false
    private(set) var unavailable: String?
    private(set) var pendingCount = 0
    private(set) var didSaveToPhotos = false
    private(set) var needsCameraPermissions = false
    private(set) var needsPhotosPermission = false
    var recordingError: String?

    private let capture: LocalMovieCapture
    private var isActive = false
    private var isPreparing = false
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    var session: AVCaptureSession { capture.session }
    var isBusy: Bool { phase != .idle }
    var countdown: Int? {
        if case let .countdown(seconds) = phase { return seconds }
        return nil
    }

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    init(queue: DispatchQueue) {
        capture = LocalMovieCapture(queue: queue)
        pendingCount = Self.pendingMovies().count
        capture.onEvent = { [weak self] event in
            DispatchQueue.main.async { [weak self] in self?.handle(event) }
        }
    }

    func prepare() {
        guard !isReady, !isPreparing else { return }
        isActive = true
        isPreparing = true
        unavailable = nil
        preparation = Task { [weak self] in
            let cameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled else { return }
            let microphoneAllowed = cameraAllowed ? await AVCaptureDevice.requestAccess(for: .audio) : false
            guard let self, !Task.isCancelled else { return }
            preparation = nil
            needsCameraPermissions = !microphoneAllowed
            if microphoneAllowed {
                capture.resume()
            } else {
                isPreparing = false
                unavailable = "请允许相机和麦克风。"
            }
        }
    }

    func suspend() {
        isActive = false
        isReady = false
        isPreparing = false
        preparation?.cancel()
        preparation = nil
        cancelCountdown()
        if phase == .starting || isRecording { phase = .saving }
        capture.suspend()
    }

    func flip() {
        guard isReady, !isBusy else { return }
        isReady = false
        isPreparing = true
        capture.flip(to: facing == .back ? .front : .back)
    }

    func toggleRecording() {
        switch phase {
        case .idle:
            guard isReady else { return }
            beginCountdown()
        case .countdown:
            cancelCountdown()
        case .recording:
            phase = .saving
            capture.stopRecording()
        case .starting, .saving:
            break
        }
    }

    private func beginCountdown() {
        phase = .countdown(3)
        let clock = ContinuousClock()
        let start = clock.now
        countdownTask = Task { [weak self] in
            for elapsed in 1...3 {
                do { try await clock.sleep(until: start.advanced(by: .seconds(elapsed))) }
                catch { return }
                guard let self, !Task.isCancelled, countdown != nil else { return }
                if elapsed < 3 { phase = .countdown(3 - elapsed) }
                else { startRecording() }
            }
        }
    }

    func cancelCountdown() {
        guard countdown != nil else { return }
        countdownTask?.cancel()
        countdownTask = nil
        phase = .idle
    }

    private func startRecording() {
        countdownTask = nil
        guard isReady, isActive, UIApplication.shared.applicationState == .active else {
            phase = .idle
            return
        }
        phase = .starting
        didSaveToPhotos = false
        needsPhotosPermission = false
        beginBackgroundTask()
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        capture.record(orientation: scene?.cameraOrientation ?? .portrait)
    }

    func retrySaving() {
        guard !isBusy, pendingCount > 0 else { return }
        beginBackgroundTask()
        savePendingMovies()
    }

    func clearSavedMessage() {
        didSaveToPhotos = false
    }

    private func handle(_ event: LocalMovieCapture.Event) {
        switch event {
        case let .camera(facing, message):
            guard isActive else { return }
            isReady = facing != nil
            isPreparing = false
            if let facing {
                self.facing = facing
                if let message { recordingError = message }
            } else {
                cancelCountdown()
            }
            unavailable = isReady ? nil : message
        case let .started(date):
            if phase == .starting { phase = .recording(date) }
        case let .finished(failure):
            if let failure {
                recordingError = failure
                phase = .idle
                endBackgroundTask()
            } else {
                savePendingMovies()
            }
        }
    }

    private func savePendingMovies() {
        phase = .saving
        needsPhotosPermission = false
        let movies = Self.pendingMovies()
        pendingCount = movies.count
        Task { await importMovies(movies) }
    }

    private func importMovies(_ movies: [URL]) async {
        defer {
            pendingCount = Self.pendingMovies().count
            phase = .idle
            endBackgroundTask()
        }
        guard !movies.isEmpty else { return }
        var authorization = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if authorization == .notDetermined {
            guard UIApplication.shared.applicationState != .background else { return }
            authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        guard authorization == .authorized || authorization == .limited else {
            needsPhotosPermission = true
            recordingError = "相册权限未开启，录像已保留。"
            return
        }

        do {
            for movie in movies {
                try await PHPhotoLibrary.shared().performChanges {
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = true
                    PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: movie, options: options)
                }
            }
            didSaveToPhotos = true
        } catch {
            recordingError = "相册保存失败，录像已保留。"
        }
    }

    private func beginBackgroundTask() {
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "保存录像") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    nonisolated fileprivate static let pendingDirectory = URL.applicationSupportDirectory
        .appendingPathComponent("PendingRecordings", isDirectory: true)

    private static func pendingMovies() -> [URL] {
        let files = try? FileManager.default.contentsOfDirectory(
            at: pendingDirectory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )
        return (files ?? []).filter { $0.pathExtension == "mov" }
    }
}

// The session and file output are accessed on the same serial queue as WiFi capture.
private final class LocalMovieCapture: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    enum Event: Sendable {
        case camera(CameraFacing?, String?)
        case started(Date)
        case finished(String?)
    }

    let session = AVCaptureSession()
    var onEvent: ((Event) -> Void)?
    private let queue: DispatchQueue
    private let output = AVCaptureMovieFileOutput()
    private var camera: AVCaptureDeviceInput?
    private var facing = CameraFacing.back
    private var wantsSession = false
    private var recordingURL: URL?
    private var notifications: [NSObjectProtocol] = []

    init(queue: DispatchQueue) {
        self.queue = queue
        super.init()
        let center = NotificationCenter.default
        notifications = [
            AVCaptureSession.wasInterruptedNotification,
            AVCaptureSession.interruptionEndedNotification,
            AVCaptureSession.runtimeErrorNotification
        ].map { name in
            center.addObserver(forName: name, object: session, queue: nil) { [weak self] note in
                let reason = (note.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
                self?.queue.async { [weak self] in
                    guard let self, wantsSession else { return }
                    if name == AVCaptureSession.interruptionEndedNotification {
                        if recordingURL == nil { startSession() }
                    } else {
                        onEvent?(.camera(nil, reason ?? "相机采集已中断。"))
                        if output.isRecording { output.stopRecording() }
                    }
                }
            }
        }
    }

    deinit { notifications.forEach(NotificationCenter.default.removeObserver) }

    func resume() {
        queue.async { [self] in
            wantsSession = true
            if recordingURL == nil { startSession() }
        }
    }

    func suspend() {
        queue.async { [self] in
            wantsSession = false
            if recordingURL == nil { stopSession() }
            else if output.isRecording { output.stopRecording() }
        }
    }

    private func startSession() {
        do {
            if camera == nil {
                let input = try cameraInput(facing)
                try configure(camera: input)
                camera = input
            }
            if !session.isRunning { session.startRunning() }
            guard session.isRunning, !session.isInterrupted else {
                throw CameraError.message("相机暂时无法启动。")
            }
            onEvent?(.camera(facing, nil))
        } catch {
            onEvent?(.camera(nil, error.localizedDescription))
        }
    }

    private func cameraInput(_ facing: CameraFacing) throws -> AVCaptureDeviceInput {
        let position: AVCaptureDevice.Position = facing == .back ? .back : .front
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            throw CameraError.message("找不到\(facing.label)相机。")
        }
        return try AVCaptureDeviceInput(device: device)
    }

    private func configure(camera: AVCaptureDeviceInput) throws {
        guard let microphone = AVCaptureDevice.default(for: .audio) else {
            throw CameraError.message("找不到麦克风。")
        }
        let audio = try AVCaptureDeviceInput(device: microphone)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(camera) else { throw CameraError.message("无法配置相机。") }
        session.addInput(camera)
        guard session.canAddInput(audio) else {
            session.removeInput(camera)
            throw CameraError.message("无法配置麦克风。")
        }
        session.addInput(audio)
        guard session.canAddOutput(output) else {
            session.removeInput(audio)
            session.removeInput(camera)
            throw CameraError.message("无法配置录像。")
        }
        session.addOutput(output)
        if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
    }

    func flip(to facing: CameraFacing) {
        queue.async { [self] in
            guard wantsSession, let camera, recordingURL == nil else { return }
            do {
                let input = try cameraInput(facing)
                session.beginConfiguration()
                defer { session.commitConfiguration() }
                session.removeInput(camera)
                guard session.canAddInput(input) else {
                    session.addInput(camera)
                    throw CameraError.message("无法切换至\(facing.label)相机。")
                }
                session.addInput(input)
                self.camera = input
                self.facing = facing
            } catch {
                onEvent?(.camera(self.facing, error.localizedDescription))
                return
            }
            onEvent?(.camera(facing, nil))
        }
    }

    func record(orientation: AVCaptureVideoOrientation) {
        queue.async { [self] in
            guard wantsSession, session.isRunning, !session.isInterrupted,
                  let camera, let connection = output.connection(with: .video), connection.isActive,
                  output.connection(with: .audio)?.isActive == true else {
                onEvent?(.finished("相机或麦克风尚未就绪。"))
                return
            }
            do {
                try FileManager.default.createDirectory(at: LocalCamera.pendingDirectory, withIntermediateDirectories: true)
            } catch {
                onEvent?(.finished("无法创建录像目录。\n\(error.localizedDescription)"))
                return
            }
            connection.setCameraOrientation(orientation, device: camera.device)
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
            recordingURL = url
            output.startRecording(to: url, recordingDelegate: self)
        }
    }

    func stopRecording() {
        queue.async { [self] in
            if output.isRecording { output.stopRecording() }
        }
    }

    private func stopSession() {
        if session.isRunning { session.stopRunning() }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        let startedAt = Date()
        queue.async { [self] in
            if wantsSession { onEvent?(.started(startedAt)) }
            else if output.isRecording { output.stopRecording() }
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection], error: Error?
    ) {
        queue.async { [self] in
            recordingURL = nil
            defer {
                if wantsSession { startSession() }
                else { stopSession() }
            }
            if let error, (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true {
                try? FileManager.default.removeItem(at: outputFileURL)
                onEvent?(.finished(error.localizedDescription))
                return
            }
            do {
                let pending = LocalCamera.pendingDirectory.appendingPathComponent(outputFileURL.lastPathComponent)
                try FileManager.default.moveItem(at: outputFileURL, to: pending)
                onEvent?(.finished(nil))
            } catch {
                onEvent?(.finished("无法保留录像文件。\n\(error.localizedDescription)"))
            }
        }
    }
}

extension UIWindowScene {
    var cameraOrientation: AVCaptureVideoOrientation {
        let orientation: UIInterfaceOrientation
        if #available(iOS 26.0, *) { orientation = effectiveGeometry.interfaceOrientation }
        else { orientation = interfaceOrientation }
        return AVCaptureVideoOrientation(rawValue: orientation.rawValue) ?? .portrait
    }
}

extension AVCaptureConnection {
    func setCameraOrientation(
        _ orientation: AVCaptureVideoOrientation, device: AVCaptureDevice, previewLayer: AVCaptureVideoPreviewLayer? = nil
    ) {
        if #available(iOS 27.0, *) {
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
            let angle = coordinator.videoRotationAngleRelative(toDeviceOrientation: orientation)
            if isVideoRotationAngleSupported(angle) { videoRotationAngle = angle }
        } else if isVideoOrientationSupported {
            videoOrientation = orientation
        }
    }
}
