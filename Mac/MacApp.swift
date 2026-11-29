import AVFoundation
import SwiftUI

@main
struct MacApp: App {
    var body: some Scene {
        Window("WiFi 镜头", id: "camera") {
            CameraWindow()
        }
        .defaultSize(width: 900, height: 625)
        .windowToolbarStyle(.unifiedCompact(showsTitle: true))
        .commands { CameraPresentationCommands() }
    }
}

private struct MinimalCameraModeKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

private extension FocusedValues {
    var minimalCameraMode: Binding<Bool>? {
        get { self[MinimalCameraModeKey.self] }
        set { self[MinimalCameraModeKey.self] = newValue }
    }
}

private struct CameraPresentationCommands: Commands {
    @FocusedValue(\.minimalCameraMode) private var minimal

    var body: some Commands {
        CommandMenu("界面") {
            Button(minimal?.wrappedValue == true ? "返回完整界面" : "极简界面") {
                if let minimal { minimal.wrappedValue.toggle() }
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(minimal == nil)
        }
    }
}

private enum OrientationChoice: String, CaseIterable {
    case automatic = "自动"
    case landscape = "横屏 16:9"
    case portrait = "竖屏 9:16"

    var shortLabel: String {
        switch self {
        case .automatic: "自动"
        case .landscape: "横屏"
        case .portrait: "竖屏"
        }
    }
}

@Observable @MainActor
private final class CameraModel {
    enum Recording {
        case idle, countingDown, starting, recording, saving
    }

    var mode = CameraMode()
    var orientationChoice = OrientationChoice.automatic {
        didSet { applyOrientation() }
    }
    private var deviceOrientation: CameraOrientation?
    var status = "正在启动 Wi-Fi…"
    var source = ""
    var ready = false
    var recording = Recording.idle
    private(set) var countdown: Int?
    private(set) var microphoneLevel = -60.0
    private var countdownTask: Task<Void, Never>?
    private(set) var recordingStart: ContinuousClock.Instant?
    private(set) var recordingEnd: ContinuousClock.Instant?
    var saved: URL?
    var error: String?
    let receiver = MacReceiver()

    func start() {
        receiver.onEvent = { [weak self] event in
            Task { @MainActor in self?.receive(event) }
        }
        receiver.start()
    }

    private func receive(_ event: ReceiverEvent) {
        switch event {
        case let .status(text): status = text
        case let .source(text): source = text
        case let .preview(ready):
            self.ready = ready
            if !ready { cancelCountdown() }
        case let .microphoneLevel(level):
            microphoneLevel = level
        case let .deviceOrientation(orientation):
            deviceOrientation = orientation
            applyOrientation()
        case let .recordingStarted(time):
            recordingStart = time
            if recording == .starting { recording = .recording }
        case let .recordingStopped(time):
            recordingEnd = time
            recording = .saving
        case let .finished(result):
            recording = .idle
            applyOrientation()
            switch result {
            case let .success(url): saved = url
            case let .failure(error):
                recordingStart = nil
                recordingEnd = nil
                self.error = error.localizedDescription
            }
        }
    }

    private func applyOrientation() {
        guard recording == .idle else { return }
        let orientation: CameraOrientation
        switch orientationChoice {
        case .automatic:
            guard let deviceOrientation else { return }
            orientation = deviceOrientation
        case .landscape: orientation = CameraOrientation(portrait: false, reversed: false)
        case .portrait: orientation = CameraOrientation(portrait: true, reversed: false)
        }
        guard mode.portrait != orientation.portrait || mode.reversedOrientation != orientation.reversed else { return }
        var nextMode = mode
        nextMode.portrait = orientation.portrait
        nextMode.reversedOrientation = orientation.reversed
        mode = nextMode
    }

    func updateMode() {
        ready = false
        error = nil
        receiver.changeMode(mode)
    }

    func toggleRecording(folderPath: String) {
        switch recording {
        case .idle:
            if ready { beginCountdown(folderPath: folderPath) }
        case .countingDown:
            cancelCountdown()
        case .starting, .recording:
            recording = .saving
            receiver.stop()
        case .saving:
            break
        }
    }

    private func beginCountdown(folderPath: String) {
        error = nil
        recordingStart = nil
        recordingEnd = nil
        recording = .countingDown
        countdown = 3
        countdownTask = Task { [weak self] in
            let clock = ContinuousClock()
            let start = clock.now
            for second in 1...3 {
                do {
                    try await clock.sleep(until: start.advanced(by: .seconds(second)))
                } catch { return }
                guard let self, !Task.isCancelled, recording == .countingDown else { return }
                if second == 3 {
                    countdown = nil
                    countdownTask = nil
                    recording = .starting
                    receiver.record(folderPath: folderPath)
                } else {
                    countdown = 3 - second
                }
            }
        }
    }

    func cancelCountdown() {
        guard recording == .countingDown else { return }
        countdownTask?.cancel()
        countdownTask = nil
        countdown = nil
        recording = .idle
        applyOrientation()
    }
}

private struct CameraWindow: View {
    @State private var model = CameraModel()
    @AppStorage("recordingFolderPath") private var recordingFolderPath = ""
    @AppStorage("showCompositionGrid") private var showCompositionGrid = false
    @State private var minimal = false
    @State private var pointerOverPreview = false

    private var minimalLayout: MinimalWindowLayout { MinimalWindowLayout(portrait: model.mode.portrait) }

    var body: some View {
        VStack(spacing: 0) {
            if !minimal { statusBar }
            preview
            if !minimal { controls }
        }
        .ignoresSafeArea(.container, edges: minimal ? .top : [])
        .frame(
            minWidth: minimal ? nil : FullWindowLayout.minimumWidth,
            minHeight: minimal ? nil : 300
        )
        .overlay(alignment: .bottomTrailing) {
            WindowResizeMode(layout: minimal ? minimalLayout : nil, portrait: model.mode.portrait)
                .frame(width: minimal ? 18 : 0, height: minimal ? 18 : 0)
                .allowsHitTesting(minimal)
        }
        .background {
            if minimal { Color.black.ignoresSafeArea() }
        }
        .focusedSceneValue(\.minimalCameraMode, $minimal)
        .toolbar(minimal ? .hidden : .automatic, for: .windowToolbar)
        .toolbar {
            if let saved = model.saved {
                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.flexible)
                }
                ToolbarItem {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([saved])
                    } label: {
                        Label(saved.lastPathComponent, systemImage: "folder")
                            .labelStyle(.titleAndIcon)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 230)
                    }
                    .buttonStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help("在访达定位 \(saved.lastPathComponent)")
                }
            }
        }
        .task { model.start() }
        .onDisappear { model.cancelCountdown() }
        .onChange(of: model.mode) { _, _ in model.updateMode() }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(model.ready ? Color.mint : Color.secondary)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(model.status)
                .lineLimit(1)
                .help(model.status)
            if let start = model.recordingStart {
                RecordingElapsed(start: start, end: model.recordingEnd)
                    .fixedSize()
            }
            Spacer(minLength: 4)
            if model.ready {
                MicrophoneMeter(level: model.microphoneLevel, width: 82)
            }
            minimalButton.controlSize(.small)
        }
        .font(.callout.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(height: FullWindowLayout.statusHeight)
    }

    private var preview: some View {
        ZStack {
            Color(white: 0.09)
            Preview(display: model.receiver.display, fill: minimal)
                .overlay {
                    if model.ready && showCompositionGrid && !minimal {
                        CompositionGrid()
                            .stroke(.white.opacity(0.48), lineWidth: 1)
                            .aspectRatio(model.mode.portrait ? 9.0 / 16 : 16.0 / 9, contentMode: .fit)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            if !model.ready {
                VStack(spacing: 10) {
                    Image(systemName: "iphone.and.arrow.right")
                        .font(.system(size: 31, weight: .light))
                        .foregroundStyle(.gray)
                    Text("在 iPhone 上选择此 Mac")
                        .font(.headline)
                    Text("两台设备需接入同一 Wi-Fi")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.white)
                .environment(\.colorScheme, .dark)
            }
            if let remaining = model.countdown {
                Text("\(remaining)")
                    .font(.system(size: 76, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .frame(width: 130, height: 130)
                    .background(.black.opacity(0.7), in: Circle())
                    .accessibilityLabel("录制倒计时 \(remaining) 秒")
            }
        }
        .accessibilityLabel("iPhone 实时预览")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if minimal && pointerOverPreview { minimalControls }
        }
        .overlay(alignment: .top) {
            if minimal {
                minimalTimecode.padding(.top, 12)
            }
        }
        .overlay(alignment: .topTrailing) {
            if minimal && pointerOverPreview {
                minimalButton
                    .padding(10)
            }
        }
        .overlay(alignment: .bottom) {
            if let error = model.error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .padding(8)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 7))
                    .padding(.horizontal, 10)
                    .padding(.bottom, minimal && pointerOverPreview ? 64 : 10)
            }
        }
        .onHover { pointerOverPreview = $0 }
    }

    private var minimalControls: some View {
        HStack {
            MicrophoneMeter(level: model.microphoneLevel)
            Spacer()
            recordingButton
        }
        .foregroundStyle(.white)
        .padding(.leading, 16)
        .padding(.trailing, 20)
        .frame(height: 56)
        .background(.black)
        .environment(\.colorScheme, .dark)
    }

    private var minimalTimecode: some View {
        RecordingElapsed(start: model.recordingStart, end: model.recordingEnd, compact: true)
            .font(.system(size: 15, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.85), radius: 2, y: 1)
            .allowsHitTesting(false)
    }

    private var minimalButton: some View {
        Button {
            minimal.toggle()
        } label: {
            Image(systemName: minimal ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
        }
        .accessibilityLabel(minimal ? "返回完整界面" : "极简界面")
        .help(minimal ? "返回完整界面（⇧⌘M）" : "切换到极简界面（⇧⌘M）")
    }

    private var controls: some View {
        @Bindable var model = model
        return HStack(spacing: 6) {
            Picker("摄像头", selection: $model.mode.camera) {
                ForEach(CameraFacing.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(model.recording != .idle)
            .help("切换前置或后置摄像头")

            Menu {
                Picker("画面方向", selection: $model.orientationChoice) {
                    ForEach(OrientationChoice.allCases, id: \.self) { choice in
                        Text(choice.rawValue).tag(choice)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Text(model.orientationChoice.shortLabel)
            }
            .fixedSize()
            .disabled(model.recording != .idle)
            .accessibilityLabel("画面方向")
            .help(model.orientationChoice.rawValue)

            Picker("分辨率", selection: $model.mode.resolution) {
                ForEach(Resolution.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(model.recording != .idle)
            .help(model.source.isEmpty
                ? "录制分辨率"
                : "\(model.source)\n录像输出 \(model.mode.dimensions)")

            Toggle(isOn: $model.mode.mirrored) {
                Image(systemName: "arrow.left.and.right")
            }
            .toggleStyle(.button)
            .accessibilityLabel("左右镜像")
            .help("左右镜像")
            .disabled(model.recording != .idle)

            Toggle(isOn: $showCompositionGrid) {
                Image(systemName: "grid")
            }
            .toggleStyle(.button)
            .accessibilityLabel("构图网格")
            .help("显示或隐藏九宫格")

            Spacer(minLength: 6)
            folderMenu
            recordingButton
        }
        .pickerStyle(.menu)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .frame(height: FullWindowLayout.controlsHeight)
    }

    private var folderMenu: some View {
        let folder = MovieRecorder.folder(for: recordingFolderPath)
        return Menu {
            Section {
                Button("打开文件夹") { openFolder() }
                Button("更改目录…") { chooseFolder() }
                    .disabled(model.recording != .idle)
            } header: {
                Text((folder.path as NSString).abbreviatingWithTildeInPath)
            }
        } label: {
            Image(systemName: "folder")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("保存目录")
        .help(folder.path)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "选择录像保存目录"
        panel.prompt = "选定"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = MovieRecorder.folder(for: recordingFolderPath)
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            do {
                let folder = try MovieRecorder.prepareFolder(for: url.path)
                recordingFolderPath = folder.path == MovieRecorder.folder(for: "").path ? "" : folder.path
                model.error = nil
            } catch {
                model.error = error.localizedDescription
            }
        }
    }

    private func openFolder() {
        do {
            let folder = try MovieRecorder.prepareFolder(for: recordingFolderPath)
            guard NSWorkspace.shared.open(folder) else {
                throw CameraError.message("无法在访达打开录像目录")
            }
        } catch {
            model.error = error.localizedDescription
        }
    }

    private var recordingButton: some View {
        Button {
            model.toggleRecording(folderPath: recordingFolderPath)
        } label: {
            recordingButtonLabel
        }
        .buttonStyle(.borderedProminent)
        .controlSize(minimal ? .large : .regular)
        .fixedSize()
        .tint(model.recording == .idle ? .accentColor : .red)
        .disabled(model.recording == .saving || (!model.ready && model.recording == .idle))
    }

    private var recordingButtonLabel: some View {
        switch model.recording {
        case .idle: Label("录制", systemImage: "record.circle")
        case .countingDown: Label("取消", systemImage: "xmark")
        case .starting, .recording: Label("停止", systemImage: "stop.fill")
        case .saving: Label("保存中…", systemImage: "stop.fill")
        }
    }
}

private enum FullWindowLayout {
    static let minimumWidth: CGFloat = 440
    static let statusHeight: CGFloat = 30
    static let controlsHeight: CGFloat = 40

    static func size(portrait: Bool, screen: CGRect, titleHeight: CGFloat) -> CGSize {
        let ratio: CGFloat = portrait ? 9.0 / 16 : 16.0 / 9
        let chromeHeight = max(30, titleHeight) + statusHeight + controlsHeight
        let previewHeight = max(190, screen.height - 32 - chromeHeight)
        let previewWidth = min(screen.width * 0.87, previewHeight * ratio)
        return CGSize(width: max(minimumWidth, previewWidth.rounded(.up)),
                      height: (previewWidth / ratio + chromeHeight).rounded(.up))
    }
}

private struct MinimalWindowLayout: Equatable {
    let portrait: Bool

    var ratio: CGSize { portrait ? CGSize(width: 9, height: 16) : CGSize(width: 16, height: 9) }

    var heightPerPoint: CGFloat { ratio.height / ratio.width }

    var minimum: CGSize {
        let width: CGFloat = portrait ? 300 : 460
        return CGSize(width: width, height: width * heightPerPoint)
    }

    var preferredWidth: CGFloat { portrait ? 340 : 670 }
}

private struct WindowResizeMode: NSViewRepresentable {
    let layout: MinimalWindowLayout?
    let portrait: Bool

    func makeNSView(context: Context) -> Attachment { Attachment() }

    func updateNSView(_ view: Attachment, context: Context) {
        guard view.layout != layout || view.portrait != portrait else { return }
        view.layout = layout
        view.portrait = portrait
        view.updateWindow()
    }

    final class Attachment: NSView {
        var layout: MinimalWindowLayout?
        var portrait = false
        private var appliedLayout: MinimalWindowLayout?
        private var appliedPortrait: Bool?
        private var standardWindow: (frame: CGRect, portrait: Bool, fullSizeContent: Bool, transparentTitlebar: Bool)?
        private var dragStart: (frame: CGRect, pointer: CGPoint)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { layout != nil }

        override func resetCursorRects() {
            guard layout != nil else { return }
            if #available(macOS 15.0, *) {
                addCursorRect(bounds, cursor: .frameResize(position: .bottomRight, directions: .all))
            } else {
                addCursorRect(bounds, cursor: .resizeLeftRight)
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let window, layout != nil else { return }
            dragStart = (window.frame, window.convertPoint(toScreen: event.locationInWindow))
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let layout, let dragStart else { return }
            let pointer = window.convertPoint(toScreen: event.locationInWindow)
            let deltaX = pointer.x - dragStart.pointer.x
            let deltaY = (dragStart.pointer.y - pointer.y) / layout.heightPerPoint
            let delta = abs(deltaX) >= abs(deltaY) ? deltaX : deltaY
            let available = window.screen?.visibleFrame
            let maxWidth = available.map {
                min($0.maxX - dragStart.frame.minX, (dragStart.frame.maxY - $0.minY) / layout.heightPerPoint)
            } ?? .greatestFiniteMagnitude
            let width = max(layout.minimum.width, min(maxWidth, dragStart.frame.width + delta))
            let height = width * layout.heightPerPoint
            window.setFrame(CGRect(x: dragStart.frame.minX, y: dragStart.frame.maxY - height,
                                   width: width, height: height), display: true)
        }

        override func mouseUp(with event: NSEvent) { dragStart = nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateWindow()
        }

        func updateWindow() {
            DispatchQueue.main.async { [weak self] in self?.applyLayout() }
        }

        private func applyLayout() {
            guard let window, layout != appliedLayout || portrait != appliedPortrait else { return }
            let visible = window.screen?.visibleFrame ?? window.frame
            if let layout {
                if standardWindow == nil {
                    standardWindow = (window.frame, appliedPortrait ?? portrait,
                                      window.styleMask.contains(.fullSizeContentView), window.titlebarAppearsTransparent)
                }
                window.styleMask.insert(.fullSizeContentView)
                window.titlebarAppearsTransparent = true
                let width = min(layout.preferredWidth, visible.width, visible.height / layout.heightPerPoint)
                let frameSize = CGSize(width: width, height: width * layout.heightPerPoint)
                window.contentAspectRatio = .zero
                window.aspectRatio = layout.ratio
                resize(window, to: frameSize, within: visible)
            } else {
                let previous = standardWindow
                if let previous {
                    window.resizeIncrements = CGSize(width: 1, height: 1)
                    if !previous.fullSizeContent { window.styleMask.remove(.fullSizeContentView) }
                    window.titlebarAppearsTransparent = previous.transparentTitlebar
                    standardWindow = nil
                }
                if let previous, previous.portrait == portrait {
                    window.setFrame(previous.frame, display: true)
                } else {
                    let titleHeight = window.frame.height - window.contentLayoutRect.height
                    let frameSize = FullWindowLayout.size(portrait: portrait, screen: visible, titleHeight: titleHeight)
                    resize(window, to: frameSize, within: visible)
                }
            }
            appliedLayout = layout
            appliedPortrait = portrait
        }

        private func resize(_ window: NSWindow, to size: CGSize, within visible: CGRect) {
            let x = max(visible.minX, min(window.frame.midX - size.width / 2, visible.maxX - size.width))
            let y = max(visible.minY, min(window.frame.midY - size.height / 2, visible.maxY - size.height))
            window.setFrame(CGRect(origin: CGPoint(x: x, y: y), size: size), display: true)
        }
    }
}

private struct MicrophoneMeter: View {
    let level: Double
    var width: CGFloat = 108

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "mic")
            VStack(spacing: 2) {
                HStack(spacing: 2) {
                    ForEach(0..<18) { index in
                        let threshold = Double(index * 3 - 51)
                        RoundedRectangle(cornerRadius: 1)
                            .fill(segmentColor(at: threshold).opacity(level >= threshold ? 1 : 0.18))
                    }
                }
                .frame(height: 11)
                HStack {
                    Text("−54")
                    Spacer()
                    Text("−36")
                    Spacer()
                    Text("−18")
                    Spacer()
                    Text("0")
                }
                .font(.system(size: 8).monospacedDigit())
            }
            .frame(width: width)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("麦克风电平")
        .accessibilityValue(level < -54 ? "低于 −54 dBFS" : "\(Int(level.rounded())) dBFS")
        .help("iPhone 麦克风电平（dBFS）")
    }

    private func segmentColor(at threshold: Double) -> Color {
        if threshold >= -3 { return .red }
        if threshold >= -12 { return .yellow }
        return .green
    }
}

private struct CompositionGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for third in 1...2 {
            let fraction = CGFloat(third) / 3
            let x = rect.minX + fraction * rect.width
            let y = rect.minY + fraction * rect.height
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

private struct RecordingElapsed: View {
    let start: ContinuousClock.Instant?
    let end: ContinuousClock.Instant?
    var compact = false

    var body: some View {
        if let start {
            if let end {
                readout(start.duration(to: end))
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    readout(start.duration(to: .now))
                }
            }
        } else {
            readout(.zero)
        }
    }

    private func readout(_ elapsed: Duration) -> some View {
        let wholeSeconds = Duration.seconds(max(0, elapsed.components.seconds))
        let text = wholeSeconds.formatted(.time(pattern: .minuteSecond(padMinuteToLength: 2)))
        return Group {
            if compact {
                Text(text)
            } else {
                Label(text, systemImage: "timer")
                    .foregroundStyle(end == nil ? Color.red : Color.secondary)
            }
        }
        .accessibilityLabel("录制时长 \(text)")
    }
}

private struct Preview: NSViewRepresentable {
    let display: AVSampleBufferDisplayLayer
    let fill: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer = display
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        let gravity: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
        guard display.videoGravity != gravity else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.videoGravity = gravity
        CATransaction.commit()
    }
}
