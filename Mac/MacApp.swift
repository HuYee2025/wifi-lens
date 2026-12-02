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

private enum CameraAppearance: String, CaseIterable {
    case silver, native

    static let storageKey = "cameraAppearance"
    var title: String { self == .silver ? "银白仪器" : "原生" }
}

private extension FocusedValues {
    var minimalCameraMode: Binding<Bool>? {
        get { self[MinimalCameraModeKey.self] }
        set { self[MinimalCameraModeKey.self] = newValue }
    }
}

private struct CameraPresentationCommands: Commands {
    @FocusedValue(\.minimalCameraMode) private var minimal
    @AppStorage(CameraAppearance.storageKey) private var appearance = CameraAppearance.silver

    var body: some Commands {
        CommandMenu("界面") {
            Button(minimal?.wrappedValue == true ? "返回完整界面" : "极简界面") {
                if let minimal { minimal.wrappedValue.toggle() }
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(minimal == nil)

            Divider()
            Menu("外观") {
                Picker("外观", selection: $appearance) {
                    ForEach(CameraAppearance.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.inline)
            }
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
    static let recordingFolderKey = "recordingFolderPath"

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
            publishRecordingControl()
        case let .microphoneLevel(level):
            microphoneLevel = level
        case let .deviceOrientation(orientation):
            deviceOrientation = orientation
            applyOrientation()
        case let .recordingCommand(command):
            handleRecordingCommand(command)
        case let .cameraSelection(facing):
            if recording == .idle, ready, mode.camera != facing {
                mode.camera = facing
            } else {
                publishRecordingControl()
            }
        case let .recordingStarted(time):
            recordingStart = time
            if recording == .starting { recording = .recording }
            publishRecordingControl()
        case let .recordingStopped(time):
            recordingEnd = time
            recording = .saving
            publishRecordingControl()
        case let .finished(result):
            recording = .idle
            applyOrientation()
            switch result {
            case .success:
                publishRecordingControl()
            case let .failure(error):
                recordingStart = nil
                recordingEnd = nil
                self.error = error.localizedDescription
                publishRecordingControl(error: self.error)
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
        publishRecordingControl()
    }

    func toggleRecording() {
        handleRecordingCommand(recording == .idle ? .start : .stop)
    }

    private func handleRecordingCommand(_ command: RecordingCommand) {
        switch (command, recording) {
        case (.start, .idle) where ready:
            let folderPath = UserDefaults.standard.string(forKey: Self.recordingFolderKey) ?? ""
            beginCountdown(folderPath: folderPath)
        case (.stop, .countingDown):
            cancelCountdown()
        case (.stop, .starting), (.stop, .recording):
            recording = .saving
            receiver.stop()
        default:
            break
        }
        publishRecordingControl()
    }

    private func publishRecordingControl(error: String? = nil) {
        let state: RecordingControlState = switch recording {
        case .idle: ready ? .ready : .preparing
        case .countingDown: .countdown(countdown ?? 3)
        case .starting: .starting
        case .recording: .recording
        case .saving: .saving
        }
        receiver.sendRecordingControl(state, error: error)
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
                    publishRecordingControl()
                    receiver.record(folderPath: folderPath)
                } else {
                    countdown = 3 - second
                    publishRecordingControl()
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
        publishRecordingControl()
    }
}

private struct CameraWindow: View {
    @State private var model = CameraModel()
    @AppStorage(CameraModel.recordingFolderKey) private var recordingFolderPath = ""
    @AppStorage("showCompositionGrid") private var showCompositionGrid = false
    @AppStorage("autoDarkenDuringRecording") private var powerSaving = true
    @AppStorage(CameraAppearance.storageKey) private var appearance = CameraAppearance.silver
    @State private var systemAppearance = NSApplication.shared.effectiveAppearance
    @State private var minimal = false
    @State private var pointerOverPreview = false

    private var minimalLayout: MinimalWindowLayout { MinimalWindowLayout(portrait: model.mode.portrait) }
    private var silver: Bool { !minimal && appearance == .silver }
    private var colorScheme: ColorScheme {
        if silver { return .light }
        return systemAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }

    var body: some View {
        VStack(spacing: 0) {
            if !minimal { statusBar }
            preview
            if !minimal { controls }
        }
        .ignoresSafeArea(.container, edges: minimal ? .top : [])
        .frame(
            minWidth: minimal ? nil : FullWindowLayout.minimumWidth(portrait: model.mode.portrait),
            minHeight: minimal ? nil : 300
        )
        .overlay(alignment: .bottomTrailing) {
            WindowResizeMode(layout: minimal ? minimalLayout : nil, portrait: model.mode.portrait)
                .frame(width: minimal ? 18 : 12, height: minimal ? 18 : 12)
        }
        .background {
            if minimal { Color.black.ignoresSafeArea() }
        }
        .focusedSceneValue(\.minimalCameraMode, $minimal)
        .toolbar(minimal ? .hidden : .automatic, for: .windowToolbar)
        .toolbarBackground(silver ? AnyShapeStyle(InstrumentSkin.face) : AnyShapeStyle(Material.bar), for: .windowToolbar)
        .toolbarBackground(silver ? .visible : .automatic, for: .windowToolbar)
        .environment(\.colorScheme, colorScheme)
        .preferredColorScheme(colorScheme)
        .onReceive(NSApplication.shared.publisher(for: \.effectiveAppearance)) { systemAppearance = $0 }
        .task {
            model.receiver.setPowerSaving(powerSaving)
            model.start()
        }
        .onDisappear { model.cancelCountdown() }
        .onChange(of: model.mode) { _, _ in model.updateMode() }
        .onChange(of: powerSaving) { _, enabled in model.receiver.setPowerSaving(enabled) }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(connectionLight)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(model.status)
                .lineLimit(1)
                .help(model.status)
            controlToggle(Toggle(isOn: $powerSaving) {
                Label("iPhone 省电息屏", systemImage: powerSaving ? "moon.fill" : "moon")
                    .labelStyle(.iconOnly)
            })
            .controlSize(.small)
            .help("录制 1 分钟后省电息屏")
            if silver {
                RecordingElapsed(start: model.recordingStart, end: model.recordingEnd, compact: true)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(InstrumentSkin.ink)
                    .monospacedDigit()
                    .padding(.horizontal, 7)
                    .frame(height: 20)
                    .background(InstrumentKeyFace.inset.bezel(corner: 3))
                    .fixedSize()
            } else if let start = model.recordingStart {
                RecordingElapsed(start: start, end: model.recordingEnd)
                    .fixedSize()
            }
            Spacer(minLength: 4)
            if model.ready {
                if silver {
                    MicrophoneMeter(level: model.microphoneLevel, width: 84, instrument: true)
                        .foregroundStyle(InstrumentSkin.muted)
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .background(InstrumentKeyFace.inset.bezel(corner: 3))
                } else {
                    MicrophoneMeter(level: model.microphoneLevel, width: 82)
                }
            }
            if silver {
                minimalButton.buttonStyle(InstrumentButtonStyle())
            } else {
                minimalButton.controlSize(.small)
            }
        }
        .font(.callout.monospacedDigit())
        .foregroundStyle(silver ? InstrumentSkin.ink : Color.secondary)
        .padding(.horizontal, 16)
        .frame(height: FullWindowLayout.statusHeight)
        .background { if silver { InstrumentPanel(seam: .bottom) } }
    }

    private var connectionLight: Color {
        if silver {
            if model.recording == .recording { return InstrumentSkin.red }
            return model.ready ? InstrumentSkin.ink : InstrumentSkin.edge
        }
        return model.ready ? .mint : .secondary
    }

    private var preview: some View {
        ZStack {
            if minimal || !model.ready {
                silver ? InstrumentSkin.preview : Color(white: 0.09)
            } else {
                silver ? InstrumentSkin.face : Color(nsColor: .windowBackgroundColor)
            }
            previewFrame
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
                    .font(.system(size: 76, weight: .semibold, design: silver ? .monospaced : .rounded))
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

    private var previewFrame: some View {
        GeometryReader { geometry in
            let aspect = CGSize(width: model.mode.width, height: model.mode.height)
            let bounds = CGRect(origin: .zero, size: geometry.size)
            let frame = minimal ? bounds : AVMakeRect(aspectRatio: aspect, insideRect: bounds)
            Preview(display: model.receiver.display, fill: minimal)
                .frame(width: frame.width, height: frame.height)
                .overlay {
                    if model.ready && showCompositionGrid && !minimal {
                        CompositionGrid().stroke(.white.opacity(0.48), lineWidth: 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .overlay {
                    if silver {
                        Rectangle().strokeBorder(InstrumentSkin.edge.opacity(0.60), lineWidth: 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .position(x: frame.midX, y: frame.midY)
        }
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
        ViewThatFits(in: .horizontal) {
            controlRow(compact: false)
            controlRow(compact: true)
        }
        .pickerStyle(.menu)
        .controlSize(.small)
        .padding(.horizontal, model.mode.portrait ? 12 : 16)
        .frame(height: FullWindowLayout.controlsHeight)
        .background { if silver { InstrumentPanel(seam: .top) } }
    }

    private func controlRow(compact: Bool) -> some View {
        @Bindable var model = model
        return HStack(spacing: model.mode.portrait ? 4 : 6) {
            cameraControl

            controlMenu {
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

            resolutionControl

            if silver {
                InstrumentSkin.edge.frame(width: 1, height: 16).accessibilityHidden(true)
            }

            if compact {
                controlMenu(showsArrow: false) {
                    Toggle("左右镜像", isOn: $model.mode.mirrored)
                        .disabled(model.recording != .idle)
                    Toggle("构图网格", isOn: $showCompositionGrid)
                } label: {
                    Label("取景辅助", systemImage: "slider.horizontal.3").labelStyle(.iconOnly)
                }
                .fixedSize()
                .help("取景辅助")
            } else {
                controlToggle(Toggle(isOn: $model.mode.mirrored) {
                    Image(systemName: "arrow.left.and.right")
                })
                .fixedSize()
                .accessibilityLabel("左右镜像")
                .help("左右镜像")
                .disabled(model.recording != .idle)

                controlToggle(Toggle(isOn: $showCompositionGrid) {
                    Image(systemName: "grid")
                })
                .fixedSize()
                .accessibilityLabel("构图网格")
                .help("显示或隐藏九宫格")
            }

            Spacer(minLength: 6)
            folderMenu
            recordingButton
        }
    }

    private var cameraControl: some View {
        @Bindable var model = model
        let picker = Picker("摄像头", selection: $model.mode.camera) {
            ForEach(CameraFacing.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        return Group {
            if silver {
                controlMenu { picker.pickerStyle(.inline) } label: { Text(model.mode.camera.label) }
                    .accessibilityLabel("摄像头")
                    .accessibilityValue(model.mode.camera.label)
            } else {
                picker.labelsHidden()
            }
        }
        .fixedSize()
        .disabled(model.recording != .idle)
        .help("切换前置或后置摄像头")
    }

    private var resolutionControl: some View {
        @Bindable var model = model
        let picker = Picker("分辨率", selection: $model.mode.resolution) {
            ForEach(Resolution.allCases, id: \.self) { Text($0.label).monospaced().tag($0) }
        }
        return Group {
            if silver {
                controlMenu { picker.pickerStyle(.inline) } label: { Text(model.mode.resolution.label).monospaced() }
                    .accessibilityLabel("分辨率")
                    .accessibilityValue(model.mode.resolution.label)
            } else {
                picker.labelsHidden()
            }
        }
        .fixedSize()
        .disabled(model.recording != .idle)
        .help(model.source.isEmpty
              ? "录制分辨率"
              : "\(model.source)\n录像输出 \(model.mode.dimensions)")
    }

    @ViewBuilder
    private func controlMenu<Options: View, Title: View>(
        showsArrow: Bool = true,
        @ViewBuilder options: () -> Options,
        @ViewBuilder label: () -> Title
    ) -> some View {
        if silver {
            Menu(content: options, label: label)
                .menuStyle(InstrumentMenuStyle(showsArrow: showsArrow))
        } else {
            Menu(content: options, label: label)
                .menuIndicator(showsArrow ? .visible : .hidden)
        }
    }

    @ViewBuilder
    private func controlToggle<Title: View>(_ toggle: Toggle<Title>) -> some View {
        if silver {
            toggle.toggleStyle(InstrumentToggleStyle())
        } else {
            toggle.toggleStyle(.button)
        }
    }

    private var folderMenu: some View {
        let folder = MovieRecorder.folder(for: recordingFolderPath)
        return controlMenu(showsArrow: false) {
            Section {
                Button("打开文件夹") { openFolder() }
                Button("更改目录…") { chooseFolder() }
                    .disabled(model.recording != .idle)
            } header: {
                Text((folder.path as NSString).abbreviatingWithTildeInPath)
            }
        } label: {
            Label("保存目录", systemImage: "folder").labelStyle(.iconOnly)
        }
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
        let button = Button {
            model.toggleRecording()
        } label: {
            recordingButtonLabel
        }
        return Group {
            if silver {
                button.buttonStyle(InstrumentButtonStyle(primary: true))
            } else {
                button.buttonStyle(.borderedProminent)
                    .controlSize(minimal ? .large : .regular)
                    .tint(model.recording == .idle ? .accentColor : .red)
            }
        }
        .fixedSize()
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
    static let statusHeight: CGFloat = 30
    static let controlsHeight: CGFloat = 40
    private static let shortToLong: CGFloat = 9.0 / 16
    private static let minimumShortEdge: CGFloat = 400

    static func minimumWidth(portrait: Bool) -> CGFloat {
        portrait ? minimumShortEdge : (minimumShortEdge / shortToLong).rounded(.up)
    }

    static func previewRatio(portrait: Bool) -> CGFloat { portrait ? shortToLong : 1 / shortToLong }

    static func chromeHeight(titleHeight: CGFloat) -> CGFloat {
        max(0, titleHeight) + statusHeight + controlsHeight
    }

    static func shortEdge(of frame: CGSize, portrait: Bool, chrome: CGFloat) -> CGFloat {
        let height = max(0, frame.height - chrome)
        return portrait ? min(frame.width, height * shortToLong) : min(height, frame.width * shortToLong)
    }

    static func size(portrait: Bool, screen: CGRect, titleHeight: CGFloat, preferredShortEdge: CGFloat?) -> CGSize {
        let chrome = chromeHeight(titleHeight: max(30, titleHeight))
        let availableHeight = max(0, screen.height - chrome)
        let defaultEdge = min(screen.width * 0.87, max(0, availableHeight - 32)) * shortToLong
        let maximum = portrait
            ? min(screen.width, availableHeight * shortToLong)
            : min(screen.width * shortToLong, availableHeight)
        let edge = max(minimumShortEdge, min(maximum, preferredShortEdge ?? defaultEdge)).rounded()
        let width = (portrait ? edge : edge / shortToLong).rounded(.up)
        let height = (portrait ? edge / shortToLong : edge) + chrome
        return CGSize(width: width, height: min(screen.height, height.rounded(.up)))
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

    final class Attachment: NSView, NSWindowDelegate {
        var layout: MinimalWindowLayout?
        var portrait = false
        private weak var originalDelegate: (any NSWindowDelegate)?
        private var appliedLayout: MinimalWindowLayout?
        private var appliedPortrait: Bool?
        private var standardWindow: (frame: CGRect, portrait: Bool, shortEdge: CGFloat,
                                     fullSizeContent: Bool, transparentTitlebar: Bool)?
        private var dragStart: (frame: CGRect, pointer: CGPoint)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            if #available(macOS 15.0, *) {
                addCursorRect(bounds, cursor: .frameResize(position: .bottomRight, directions: .all))
            } else {
                addCursorRect(bounds, cursor: .resizeLeftRight)
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            dragStart = (window.frame, window.convertPoint(toScreen: event.locationInWindow))
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let dragStart else { return }
            let pointer = window.convertPoint(toScreen: event.locationInWindow)
            let heightPerPoint = layout?.heightPerPoint ?? 1 / FullWindowLayout.previewRatio(portrait: portrait)
            let chrome = layout == nil ? fullChromeHeight(in: window) : 0
            let deltaX = pointer.x - dragStart.pointer.x
            let deltaY = (dragStart.pointer.y - pointer.y) / heightPerPoint
            let delta = abs(deltaX) >= abs(deltaY) ? deltaX : deltaY
            let available = window.screen?.visibleFrame
            let maxWidth = available.map {
                min($0.maxX - dragStart.frame.minX, (dragStart.frame.maxY - $0.minY - chrome) / heightPerPoint)
            } ?? .greatestFiniteMagnitude
            let minimum = layout?.minimum.width ?? FullWindowLayout.minimumWidth(portrait: portrait)
            let width = max(minimum, min(maxWidth, dragStart.frame.width + delta))
            let height = min(available?.height ?? .greatestFiniteMagnitude, width * heightPerPoint + chrome)
            window.setFrame(CGRect(x: dragStart.frame.minX, y: dragStart.frame.maxY - height,
                                   width: width, height: height), display: true)
        }

        override func mouseUp(with event: NSEvent) { dragStart = nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateWindow()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window, window !== newWindow, window.delegate === self {
                window.delegate = originalDelegate
                originalDelegate = nil
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || originalDelegate?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            if originalDelegate?.responds(to: selector) == true { return originalDelegate }
            return super.forwardingTarget(for: selector)
        }

        func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
            let proposed = originalDelegate?.windowWillResize?(sender, to: frameSize) ?? frameSize
            guard layout == nil, sender.inLiveResize, let visible = sender.screen?.visibleFrame else { return proposed }
            let current = sender.frame.size
            let ratio = FullWindowLayout.previewRatio(portrait: portrait)
            let chrome = fullChromeHeight(in: sender)
            let deltaX = abs(proposed.width - current.width)
            let deltaY = abs(proposed.height - current.height) * ratio
            let desiredWidth = deltaX >= deltaY ? proposed.width : (proposed.height - chrome) * ratio
            let maximum = min(visible.width, (visible.height - chrome) * ratio)
            let minimum = FullWindowLayout.minimumWidth(portrait: portrait)
            let width = max(minimum, min(maximum, desiredWidth)).rounded()
            return CGSize(width: width, height: min(visible.height, (width / ratio + chrome).rounded()))
        }

        private func fullChromeHeight(in window: NSWindow) -> CGFloat {
            FullWindowLayout.chromeHeight(titleHeight: window.frame.height - window.contentLayoutRect.height)
        }

        func updateWindow() {
            DispatchQueue.main.async { [weak self] in self?.applyLayout() }
        }

        private func applyLayout() {
            guard let window else { return }
            if window.delegate !== self {
                originalDelegate = window.delegate
                window.delegate = self
            }
            guard layout != appliedLayout || portrait != appliedPortrait else { return }
            let visible = window.screen?.visibleFrame ?? window.frame
            if let layout {
                if standardWindow == nil {
                    let wasPortrait = appliedPortrait ?? portrait
                    let shortEdge = FullWindowLayout.shortEdge(of: window.frame.size, portrait: wasPortrait,
                                                               chrome: fullChromeHeight(in: window))
                    standardWindow = (window.frame, wasPortrait, shortEdge,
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
                    let shortEdge = previous?.shortEdge ?? appliedPortrait.map { oldPortrait in
                        FullWindowLayout.shortEdge(of: window.frame.size, portrait: oldPortrait,
                                                   chrome: FullWindowLayout.chromeHeight(titleHeight: titleHeight))
                    }
                    let frameSize = FullWindowLayout.size(portrait: portrait, screen: visible,
                                                          titleHeight: titleHeight, preferredShortEdge: shortEdge)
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
    var instrument = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "mic")
            VStack(spacing: 2) {
                HStack(spacing: 2) {
                    ForEach(0..<18) { index in
                        let threshold = Double(index * 3 - 51)
                        RoundedRectangle(cornerRadius: instrument ? 0.5 : 1)
                            .fill(segmentColor(at: threshold).opacity(level >= threshold ? 1 : 0.18))
                    }
                }
                .frame(height: instrument ? 7 : 11)
                HStack {
                    Text("−54")
                    Spacer()
                    Text("−36")
                    Spacer()
                    Text("−18")
                    Spacer()
                    Text("0")
                }
                .font(.system(size: 8, design: instrument ? .monospaced : .default).monospacedDigit())
            }
            .frame(width: width)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("麦克风电平")
        .accessibilityValue(level < -54 ? "低于 −54 dBFS" : "\(Int(level.rounded())) dBFS")
        .help("iPhone 麦克风电平（dBFS）")
    }

    private func segmentColor(at threshold: Double) -> Color {
        if instrument { return threshold >= -3 ? InstrumentSkin.red : InstrumentSkin.ink }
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
