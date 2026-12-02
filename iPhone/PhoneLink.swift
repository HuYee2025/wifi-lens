import AVFoundation
import Network
import Observation
import UIKit

@MainActor @Observable
final class PhoneModel {
    private(set) var hosts: [NWEndpoint] = []
    private(set) var endpoint: NWEndpoint?
    private(set) var connected = false
    private(set) var recordingStartedAt: Date?
    private(set) var recordingControl: RecordingControlState?
    private(set) var awaitingControl = false
    private(set) var mode: CameraMode?
    private(set) var supportsCameraSelection = false
    private(set) var powerSaving: Bool?
    private(set) var cameraFailed = false
    private(set) var needsConnectionSettings = false
    var connectionError: String?
    var recordingError: String?

    private let link: PhoneLink
    private var requestID: UUID?
    @ObservationIgnored private var connectionTimeout: Task<Void, Never>?
    @ObservationIgnored private var controlTimeout: Task<Void, Never>?

    var previewSession: AVCaptureSession { link.previewSession }
    var isSearching: Bool { requestID != nil && endpoint == nil }
    var recording: Bool { recordingStartedAt != nil }

    init(queue: DispatchQueue) {
        link = PhoneLink(queue: queue)
        link.onEvent = { [weak self] request, event in
            DispatchQueue.main.async { [weak self] in
                guard let self, requestID == request else { return }
                receive(event)
            }
        }
    }

    func search() {
        guard requestID == nil else { return }
        let request = UUID()
        requestID = request
        needsConnectionSettings = false
        connectionError = nil
        link.browse(request)
    }

    func connect(_ endpoint: NWEndpoint) {
        guard let request = requestID, isSearching, hosts.contains(endpoint) else { return }
        self.endpoint = endpoint
        Task {
            let cameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
            guard requestID == request else { return }
            let microphoneAllowed = cameraAllowed ? await AVCaptureDevice.requestAccess(for: .audio) : false
            guard requestID == request else { return }
            guard microphoneAllowed else {
                failConnection("请允许相机和麦克风。", needsSettings: true)
                return
            }
            link.connect(endpoint, request: request)
            connectionTimeout = Task {
                do { try await Task.sleep(for: .seconds(8)) }
                catch { return }
                failConnection("连接 Mac 超时。")
            }
        }
    }

    func reportOrientation() {
        let orientation: CameraOrientation
        switch UIDevice.current.orientation {
        case .portrait: orientation = CameraOrientation(portrait: true, reversed: false)
        case .portraitUpsideDown: orientation = CameraOrientation(portrait: true, reversed: true)
        case .landscapeLeft: orientation = CameraOrientation(portrait: false, reversed: false)
        case .landscapeRight: orientation = CameraOrientation(portrait: false, reversed: true)
        default: return
        }
        link.sendOrientation(orientation)
    }

    var recordingAction: RecordingCommand? {
        switch recordingControl {
        case .ready: .start
        case .countdown, .starting, .recording: .stop
        case .preparing, .saving, nil: nil
        }
    }

    var canFlip: Bool {
        connected && supportsCameraSelection && mode != nil && recordingAction == .start && !awaitingControl
    }

    var canDisconnect: Bool {
        !recording && recordingAction != .stop && !awaitingControl
    }

    func requestRecordingAction() {
        guard connected, let recordingAction else { return }
        requestControl(.recordingCommand(recordingAction))
    }

    func requestCameraFlip() {
        guard canFlip, let mode else { return }
        requestControl(.cameraSelection(mode.camera == .back ? .front : .back))
    }

    private func requestControl(_ message: Message) {
        guard !awaitingControl else { return }
        awaitingControl = true
        link.send(message)
        controlTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            self?.awaitingControl = false
            self?.recordingError = "Mac 暂未响应。"
        }
    }

    private func finishControlRequest() {
        controlTimeout?.cancel()
        controlTimeout = nil
        awaitingControl = false
    }

    func failConnection(_ message: String, needsSettings: Bool = false) {
        stop()
        needsConnectionSettings = needsSettings
        connectionError = message
    }

    func stop() {
        requestID = nil
        link.stop()
        connectionTimeout?.cancel()
        connectionTimeout = nil
        hosts = []
        endpoint = nil
        connected = false
        mode = nil
        supportsCameraSelection = false
        powerSaving = nil
        cameraFailed = false
        connectionError = nil
        needsConnectionSettings = false
        recordingStartedAt = nil
        recordingControl = nil
        recordingError = nil
        finishControlRequest()
    }

    private func receive(_ event: PhoneLink.Event) {
        switch event {
        case let .hosts(hosts):
            if isSearching { self.hosts = hosts }
        case let .discoveryFailed(message, needsSettings):
            if isSearching { failConnection(message, needsSettings: needsSettings) }
        case .connected:
            connectionTimeout?.cancel()
            connectionTimeout = nil
            connected = true
        case .disconnected:
            failConnection(connected ? "与 Mac 断开连接。" : "无法连接 Mac。")
        case let .configured(configuration):
            mode = configuration.mode
            supportsCameraSelection = configuration.supportsCameraSelection == true
            powerSaving = configuration.powerSaving
            cameraFailed = false
            recordingControl = configuration.supportsRemoteRecording == true ? .preparing : nil
            finishControlRequest()
        case .cameraFailed:
            mode = nil
            cameraFailed = true
        case let .recording(active):
            if active { recordingStartedAt = recordingStartedAt ?? .now }
            else { recordingStartedAt = nil }
        case let .recordingControl(state, error):
            recordingControl = state
            finishControlRequest()
            if let error { recordingError = error }
        case .orientationRequested:
            reportOrientation()
        case let .powerSaving(enabled):
            powerSaving = enabled
        }
    }

    static func name(_ endpoint: NWEndpoint) -> String {
        if case let .service(name, _, _, _) = endpoint { return name }
        return "Mac"
    }
}

private final class PhoneLink {
    enum Event {
        case hosts([NWEndpoint])
        case discoveryFailed(String, needsSettings: Bool)
        case connected, disconnected
        case configured(Configuration), cameraFailed
        case recording(Bool), recordingControl(RecordingControlState, String?)
        case orientationRequested, powerSaving(Bool)
    }

    var onEvent: ((UUID, Event) -> Void)?
    private let queue: DispatchQueue
    private let capture: PhoneCapture
    var previewSession: AVCaptureSession { capture.session }
    private var browser: NWBrowser?
    private var wire: Wire?
    private var latestGeneration = 0
    private var reportsOrientation = false
    private var lastReportedOrientation: CameraOrientation?

    init(queue: DispatchQueue) {
        self.queue = queue
        capture = PhoneCapture(queue: queue)
    }

    func browse(_ request: UUID) {
        queue.async { [self] in
            stopBrowsing()
            let browser = NWBrowser(for: .bonjour(type: Wire.service, domain: nil), using: Wire.wifi())
            self.browser = browser
            browser.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case let .waiting(error), let .failed(error):
                    if case .dns(-65570) = error { // kDNSServiceErr_PolicyDenied
                        onEvent?(request, .discoveryFailed("请允许访问本地网络。", needsSettings: true))
                    } else if case .failed = state {
                        onEvent?(request, .discoveryFailed("无法查找 Mac。", needsSettings: false))
                    }
                default: break
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let endpoints = Set(results.map(\.endpoint)).sorted {
                    String(describing: $0) < String(describing: $1)
                }
                self?.onEvent?(request, .hosts(endpoints))
            }
            browser.start(queue: queue)
        }
    }

    func connect(_ endpoint: NWEndpoint, request: UUID) {
        queue.async { [self] in
            guard wire == nil else { return }
            stopBrowsing()
            latestGeneration = 0
            reportsOrientation = false
            lastReportedOrientation = nil
            let wire = Wire(NWConnection(to: endpoint, using: Wire.wifi()), queue: queue)
            self.wire = wire
            capture.send = { [weak self, weak wire] message in
                if case .failure = message {
                    self?.onEvent?(request, .cameraFailed)
                }
                wire?.send(message)
            }
            wire.onReady = { [weak self] in self?.onEvent?(request, .connected) }
            wire.onMessage = { [weak self] message in
                guard let self else { return }
                switch message {
                case let .configure(config):
                    guard config.generation > latestGeneration else { return }
                    latestGeneration = config.generation
                    onEvent?(request, .configured(config))
                    capture.configure(config)
                case .keyframe:
                    capture.requestKeyframe()
                case let .recordingState(active):
                    onEvent?(request, .recording(active))
                case let .recordingControl(state, error):
                    onEvent?(request, .recordingControl(state, error))
                case .requestOrientation:
                    reportsOrientation = true
                    onEvent?(request, .orientationRequested)
                case let .powerSaving(enabled):
                    onEvent?(request, .powerSaving(enabled))
                default:
                    throw CameraError.invalidPacket
                }
            }
            wire.onEnd = { [weak self] _ in
                guard let self else { return }
                self.wire = nil
                capture.stop()
                capture.send = nil
                onEvent?(request, .disconnected)
            }
            wire.start()
        }
    }

    func sendOrientation(_ orientation: CameraOrientation) {
        queue.async { [self] in
            guard let wire, reportsOrientation, lastReportedOrientation != orientation else { return }
            lastReportedOrientation = orientation
            wire.send(.deviceOrientation(orientation))
        }
    }

    func send(_ message: Message) {
        queue.async { [self] in wire?.send(message) }
    }

    func stop() {
        queue.async { [self] in
            wire?.close()
            stopBrowsing()
        }
    }

    private func stopBrowsing() {
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
    }
}
