import AVFoundation
import Network
import Observation
import UIKit

@MainActor @Observable
final class PhoneModel {
    var hosts: [NWBrowser.Result] = []
    var status = "正在查找 Mac…"
    var connected = false
    private(set) var recording = false
    private(set) var recordingControl: RecordingControlState?
    private(set) var awaitingRecordingControl = false
    var recordingError: String?
    var mode: CameraMode?
    var localNetworkDenied = false
    private let link = PhoneLink()
    @ObservationIgnored private var recordingResponseTimeout: Task<Void, Never>?

    var previewSession: AVCaptureSession { link.previewSession }

    init() {
        link.onHosts = { [weak self] hosts in
            Task { @MainActor in self?.hosts = hosts }
        }
        link.onStatus = { [weak self] status, connected, mode in
            Task { @MainActor in
                self?.status = status
                self?.connected = connected
                self?.mode = mode
                if !connected {
                    self?.recording = false
                    self?.recordingControl = nil
                    self?.finishRecordingRequest()
                }
            }
        }
        link.onOrientationRequested = { [weak self] in
            Task { @MainActor in self?.reportOrientation() }
        }
        link.onRecording = { [weak self] active in
            Task { @MainActor in self?.recording = active }
        }
        link.onRecordingControl = { [weak self] control, error in
            Task { @MainActor in
                self?.recordingControl = control
                self?.finishRecordingRequest()
                if let error { self?.recordingError = error }
            }
        }
        link.onNetworkPermission = { [weak self] denied in
            Task { @MainActor in
                self?.localNetworkDenied = denied
                if denied { self?.hosts = [] }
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

    func browse() { link.browse() }

    func retry() {
        status = "正在查找 Mac…"
        localNetworkDenied = false
        link.browse(restart: true)
    }

    func connect(_ endpoint: NWEndpoint) async {
        connected = true
        status = "正在请求相机和麦克风权限…"
        guard await AVCaptureDevice.requestAccess(for: .video),
              await AVCaptureDevice.requestAccess(for: .audio) else {
            connected = false
            status = "请在系统设置中允许相机和麦克风。"
            return
        }
        link.connect(endpoint)
    }

    func disconnect() { link.disconnect() }

    var recordingAction: RecordingCommand? {
        switch recordingControl {
        case .ready: .start
        case .countdown, .starting, .recording: .stop
        case .preparing, .saving, nil: nil
        }
    }

    func requestRecordingAction() {
        guard connected, !awaitingRecordingControl, let recordingAction else { return }
        awaitingRecordingControl = true
        link.sendRecordingCommand(recordingAction)
        recordingResponseTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            self?.awaitingRecordingControl = false
            self?.recordingError = "Mac 暂未响应。"
        }
    }

    private func finishRecordingRequest() {
        recordingResponseTimeout?.cancel()
        recordingResponseTimeout = nil
        awaitingRecordingControl = false
    }

    func stop() {
        link.stop()
        hosts = []
    }

    static func name(_ endpoint: NWEndpoint) -> String {
        if case let .service(name, _, _, _) = endpoint { return name }
        return "Mac"
    }
}

private final class PhoneLink {
    var onHosts: (([NWBrowser.Result]) -> Void)?
    var onStatus: ((String, Bool, CameraMode?) -> Void)?
    var onNetworkPermission: ((Bool) -> Void)?
    var onRecording: ((Bool) -> Void)?
    var onRecordingControl: ((RecordingControlState?, String?) -> Void)?
    var onOrientationRequested: (() -> Void)?

    private let queue: DispatchQueue
    private let capture: PhoneCapture
    var previewSession: AVCaptureSession { capture.session }
    private var browser: NWBrowser?
    private var wire: Wire?
    private var latestGeneration = 0
    private var supportsRemoteRecording = false
    private var reportsOrientation = false
    private var lastReportedOrientation: CameraOrientation?

    init() {
        let queue = DispatchQueue(label: "art.huyee.phonecamera.capture")
        self.queue = queue
        capture = PhoneCapture(queue: queue)
    }

    func browse(restart: Bool = false) {
        queue.async { [self] in
            if restart { stopBrowsing() }
            guard browser == nil else { return }
            let browser = NWBrowser(for: .bonjour(type: Wire.service, domain: nil), using: Wire.wifi())
            self.browser = browser
            browser.stateUpdateHandler = { [weak self] state in
                guard let self, wire == nil else { return }
                switch state {
                case .ready:
                    onNetworkPermission?(false)
                    onStatus?("选择运行「WiFi 镜头」的 Mac", false, nil)
                case let .waiting(error), let .failed(error):
                    if case .dns(-65570) = error { // kDNSServiceErr_PolicyDenied
                        onNetworkPermission?(true)
                        onStatus?("请在设置中允许「WiFi 镜头」访问本地网络。", false, nil)
                    } else {
                        onStatus?("无法查找 Mac：\(error.localizedDescription)", false, nil)
                    }
                default: break
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                self?.onHosts?(results.sorted {
                    String(describing: $0.endpoint) < String(describing: $1.endpoint)
                })
            }
            browser.start(queue: queue)
        }
    }

    func connect(_ endpoint: NWEndpoint) {
        queue.async { [self] in
            guard wire == nil else { return }
            latestGeneration = 0
            supportsRemoteRecording = false
            reportsOrientation = false
            lastReportedOrientation = nil
            let wire = Wire(NWConnection(to: endpoint, using: Wire.wifi()), queue: queue)
            self.wire = wire
            capture.send = { [weak self, weak wire] message in
                if case let .failure(_, reason) = message {
                    self?.onStatus?(reason, true, nil)
                    if self?.supportsRemoteRecording == true { self?.onRecordingControl?(.preparing, nil) }
                }
                wire?.send(message)
            }
            wire.onReady = { [weak self] in self?.onStatus?("已连接，等待 Mac 选择画面", true, nil) }
            wire.onMessage = { [weak self] message in
                guard let self else { return }
                switch message {
                case let .configure(config):
                    guard config.generation > latestGeneration else { return }
                    latestGeneration = config.generation
                    supportsRemoteRecording = config.supportsRemoteRecording == true
                    onRecordingControl?(supportsRemoteRecording ? .preparing : nil, nil)
                    onStatus?("\(config.mode.camera.label)相机与麦克风 · Wi-Fi", true, config.mode)
                    capture.configure(config)
                case .keyframe:
                    capture.requestKeyframe()
                case let .recordingState(active):
                    onRecording?(active)
                case let .recordingControl(state, error):
                    if supportsRemoteRecording { onRecordingControl?(state, error) }
                case .requestOrientation:
                    reportsOrientation = true
                    onOrientationRequested?()
                default:
                    throw CameraError.invalidPacket
                }
            }
            wire.onEnd = { [weak self] reason in
                guard let self else { return }
                self.wire = nil
                capture.stop()
                capture.send = nil
                onRecording?(false)
                onStatus?(reason ?? "已断开，选择 Mac 重新连接", false, nil)
            }
            onStatus?("正在连接 Mac…", true, nil)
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

    func sendRecordingCommand(_ command: RecordingCommand) {
        queue.async { [self] in
            if supportsRemoteRecording { wire?.send(.recordingCommand(command)) }
        }
    }

    func disconnect() { queue.async { [self] in wire?.close() } }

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
