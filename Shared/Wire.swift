import Foundation
import Network

enum Resolution: Int, CaseIterable, Codable {
    case hd = 1080, qhd = 1440, uhd = 2160

    var label: String { self == .uhd ? "4K" : "\(rawValue)p" }
    var width: Int { rawValue * 16 / 9 }
    var bitrate: Int {
        switch self {
        case .hd: 8_000_000
        case .qhd: 15_000_000
        case .uhd: 30_000_000
        }
    }
}

enum CameraFacing: String, CaseIterable, Codable {
    case back, front

    var label: String { self == .back ? "后置" : "前置" }
}

struct CameraOrientation: Codable, Equatable {
    let portrait: Bool
    let reversed: Bool
}

struct CameraMode: Codable, Equatable {
    var resolution: Resolution
    var portrait: Bool
    var reversedOrientation = false
    var camera: CameraFacing
    var mirrored: Bool

    init(
        resolution: Resolution = .hd, portrait: Bool = false,
        camera: CameraFacing = .back, mirrored: Bool = false
    ) {
        self.resolution = resolution
        self.portrait = portrait
        self.camera = camera
        self.mirrored = mirrored
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try values.decode(Resolution.self, forKey: .resolution)
        portrait = try values.decode(Bool.self, forKey: .portrait)
        reversedOrientation = try values.decodeIfPresent(Bool.self, forKey: .reversedOrientation) ?? false
        camera = try values.decodeIfPresent(CameraFacing.self, forKey: .camera) ?? .back
        mirrored = try values.decodeIfPresent(Bool.self, forKey: .mirrored) ?? false
    }

    var width: Int { portrait ? resolution.rawValue : resolution.width }
    var height: Int { portrait ? resolution.width : resolution.rawValue }
    var dimensions: String { "\(width) × \(height)" }
}

struct Configuration: Codable {
    let mode: CameraMode
    let generation: Int
    var supportsRemoteRecording: Bool? = nil
    var supportsCameraSelection: Bool? = nil
    var powerSaving: Bool? = nil
}

enum RecordingCommand: String, Codable {
    case start, stop
}

enum RecordingControlState: Codable {
    case preparing, ready, countdown(Int), starting, recording, saving
}

enum CameraError: LocalizedError {
    case message(String)
    case invalidPacket

    var errorDescription: String? {
        switch self {
        case let .message(message): message
        case .invalidPacket: "无法读取 Wi-Fi 音视频数据"
        }
    }
}

enum Message: Codable {
    case configure(Configuration)
    case keyframe
    case recordingState(Bool)
    case recordingCommand(RecordingCommand)
    case recordingControl(RecordingControlState, String?)
    case cameraSelection(CameraFacing)
    case powerSaving(Bool)
    case requestOrientation
    case deviceOrientation(CameraOrientation)
    case videoFormat(Int, VideoFormat)
    case audioFormat(Int, AudioFormat)
    case video(Int, MediaSample)
    case audio(Int, MediaSample)
    case failure(Int, String)
}

// All callbacks and sends run on the connection owner's serial queue.
final class Wire {
    static let service = "_phonecamera._tcp"
    private static let maxPacket = 8 * 1024 * 1024

    static func wifi() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredInterfaceType = .wifi
        return parameters
    }

    var onReady: (() -> Void)?
    var onMessage: ((Message) throws -> Void)?
    var onEnd: ((String?) -> Void)?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let encoder = PropertyListEncoder()
    private let decoder = PropertyListDecoder()
    private var pendingBytes = 0
    private var ended = false

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
        encoder.outputFormat = .binary
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !ended else { return }
            switch state {
            case .ready:
                guard connection.currentPath?.usesInterfaceType(.wifi) == true else {
                    return close("连接未使用 Wi-Fi")
                }
                onReady?()
                receiveHeader()
            case let .failed(error), let .waiting(error):
                close(error.localizedDescription)
            case .cancelled:
                close()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ message: Message) {
        guard !ended else { return }
        do {
            let payload = try encoder.encode(message)
            guard payload.count <= Self.maxPacket else { throw CameraError.invalidPacket }
            guard pendingBytes + payload.count < Self.maxPacket * 2 else {
                return close("Wi-Fi 连接跟不上视频传输，请重新连接")
            }
            var length = UInt32(payload.count).bigEndian
            var frame = withUnsafeBytes(of: &length) { Data($0) }
            frame.append(payload)
            let count = frame.count
            pendingBytes += count
            connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                pendingBytes -= count
                if let error { close(error.localizedDescription) }
            })
        } catch {
            close(error.localizedDescription)
        }
    }

    func close(_ reason: String? = nil) {
        guard !ended else { return }
        ended = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        onEnd?(reason)
    }

    private func receiveHeader() {
        read(4) { [weak self] header in
            guard let self else { return }
            let size = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.maxPacket).contains(size) else {
                return close(CameraError.invalidPacket.localizedDescription)
            }
            read(size) { [weak self] payload in
                guard let self else { return }
                do {
                    try onMessage?(decoder.decode(Message.self, from: payload))
                    if !ended { receiveHeader() }
                } catch {
                    close(error.localizedDescription)
                }
            }
        }
    }

    private func read(_ count: Int, complete: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, end, error in
            guard let self, !ended else { return }
            if let error { return close(error.localizedDescription) }
            guard let data, data.count == count else {
                return close(end && data == nil ? nil : CameraError.invalidPacket.localizedDescription)
            }
            complete(data)
        }
    }
}
