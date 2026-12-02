import AVFoundation
import Network
import SwiftUI

@main
struct PhoneApp: App {
    var body: some Scene {
        WindowGroup { PhoneView() }
    }
}

private struct PhoneView: View {
    private static let cameraQueue = DispatchQueue(label: "art.huyee.phonecamera.capture")

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var model = PhoneModel(queue: PhoneView.cameraQueue)
    @State private var camera = LocalCamera(queue: PhoneView.cameraQueue)
    @State private var darkened = false
    @State private var showsMacPicker = false
    @State private var teleprompterFullScreen = false
    @State private var interfaceOrientation = UIInterfaceOrientation.unknown
    @State private var portraitBottomInset: CGFloat?
    @AppStorage("localTeleprompterEnabled") private var showsTeleprompter = false
    @AppStorage("autoDarkenDuringRecording") private var legacyPowerSaving = true

    private var usesWiFi: Bool { model.endpoint != nil }
    private var isRecording: Bool { usesWiFi ? model.recording : camera.isRecording }

    private var darkenRecordingStart: Date? {
        guard usesWiFi, model.powerSaving ?? legacyPowerSaving,
              !showsTeleprompter, scenePhase != .background else { return nil }
        return model.recordingStartedAt
    }

    private var showsPowerSavingScreen: Bool { darkenRecordingStart != nil && darkened }
    private var hidesSystemUI: Bool { showsPowerSavingScreen || teleprompterFullScreen }
    private var actionError: String? { model.connectionError ?? (usesWiFi ? model.recordingError : camera.recordingError) }
    private var isSearchTimerRunning: Bool { scenePhase == .active && model.isSearching && !showsMacPicker }

    var body: some View {
        captureScreen
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
        .defersSystemGestures(on: isRecording ? .bottom : [])
        .fullScreenCover(isPresented: Binding(
            get: { showsPowerSavingScreen },
            set: { darkened = $0 }
        )) {
            Button {
                darkened = false
            } label: {
                Color.black.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .ignoresSafeArea()
            .accessibilityLabel("录制中，轻点恢复界面")
            .statusBarHidden(true)
            .persistentSystemOverlays(.hidden)
            .defersSystemGestures(on: .bottom)
            .interactiveDismissDisabled()
        }
        .statusBarHidden(hidesSystemUI)
        .persistentSystemOverlays(hidesSystemUI ? .hidden : .automatic)
        .onAppear { UIDevice.current.beginGeneratingDeviceOrientationNotifications() }
        .onDisappear { UIDevice.current.endGeneratingDeviceOrientationNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            if #unavailable(iOS 26.0),
               let orientation = UIInterfaceOrientation(rawValue: UIDevice.current.orientation.rawValue),
               orientation.isLandscape {
                interfaceOrientation = orientation
            }
            if usesWiFi { model.reportOrientation() }
        }
        .background {
            CameraOrientationObserver(orientation: $interfaceOrientation)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .task(id: darkenRecordingStart) {
            guard let start = darkenRecordingStart else {
                darkened = false
                return
            }
            do {
                try await Task.sleep(for: .seconds(max(0, 60 - Date.now.timeIntervalSince(start))))
                if !Task.isCancelled { darkened = true }
            } catch {}
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active, !usesWiFi { camera.prepare() }
            if phase != .active { camera.cancelCountdown() }
            if phase == .background {
                showsMacPicker = false
                model.stop()
                camera.suspend()
            }
        }
        .onChange(of: usesWiFi) { _, enabled in
            if !enabled, scenePhase == .active { camera.prepare() }
        }
        .onChange(of: scenePhase != .background, initial: true) { _, keepAwake in
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
        .task(id: isSearchTimerRunning) {
            guard isSearchTimerRunning else { return }
            do {
                try await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { model.failConnection("未找到 Mac。") }
            } catch {}
        }
        .task(id: model.hosts) {
            guard model.isSearching, !model.hosts.isEmpty, !showsMacPicker else { return }
            do {
                try await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, model.isSearching else { return }
                if model.hosts.count == 1, let host = model.hosts.first { connect(host) }
                else if model.hosts.count > 1 { showsMacPicker = true }
            } catch {}
        }
        .confirmationDialog("选择 Mac", isPresented: $showsMacPicker, titleVisibility: .visible) {
            ForEach(model.hosts, id: \.self) { host in
                Button(PhoneModel.name(host)) { connect(host) }
            }
            Button("取消", role: .cancel) { model.stop() }
        }
        .alert("提示", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { dismissError() } }
        )) {
            if model.connectionError != nil ? model.needsConnectionSettings : (!usesWiFi && camera.needsPhotosPermission) {
                Button("设置", action: openSettings)
            }
            Button("好", role: .cancel, action: dismissError)
        } message: {
            Text(actionError ?? "")
        }
    }

    private func dismissError() {
        if model.connectionError != nil { model.connectionError = nil }
        else if usesWiFi { model.recordingError = nil }
        else { camera.recordingError = nil }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    private func toggleWiFi() {
        if model.isSearching || usesWiFi { model.stop() }
        else { model.search() }
    }

    private func connect(_ host: NWEndpoint) {
        guard model.isSearching, model.hosts.contains(host), !camera.isBusy else { return }
        camera.suspend()
        model.connect(host)
    }

    private var captureScreen: some View {
        GeometryReader { geometry in
            let space = geometry.size
            let safe = geometry.safeAreaInsets
            let landscape = space.width > space.height
            let controlsOnLeft = landscape && interfaceOrientation == .landscapeLeft
            let rotation = Angle.degrees(landscape ? (controlsOnLeft ? 90 : -90) : 0)
            let sideInset = controlsOnLeft ? safe.leading : safe.trailing
            let bottomInset = portraitBottomInset ?? (safe.bottom > 0 ? 34 : 0)
            let length = landscape ? space.width + sideInset - bottomInset : space.height
            let breadth = landscape ? space.height + safe.top + safe.bottom : space.width
            let toolbarHeight: CGFloat = 50
            let toolbarSpacing: CGFloat = 12
            let bottomPadding: CGFloat = 6
            let reserved = toolbarHeight + toolbarSpacing + bottomPadding
            let aspect: CGFloat = 16.0 / 9.0
            let previewBreadth = min(breadth, max(0, length - reserved) / aspect)
            let previewLength = previewBreadth * aspect
            let margin = (length - previewLength - reserved) / 2
            let stageSize = teleprompterFullScreen ? space : CGSize(
                width: landscape ? previewLength : previewBreadth,
                height: landscape ? previewBreadth : previewLength
            )

            let center: (CGFloat) -> CGPoint = { offset in
                guard landscape else { return CGPoint(x: space.width / 2, y: offset) }
                return CGPoint(x: controlsOnLeft ? space.width - offset : offset, y: breadth / 2 - safe.top)
            }

            ZStack {
                captureStage(size: stageSize, rotation: rotation, controlsOnLeft: controlsOnLeft)
                    .frame(width: stageSize.width, height: stageSize.height)
                    .position(
                        teleprompterFullScreen
                            ? CGPoint(x: space.width / 2, y: space.height / 2)
                            : center(margin + previewLength / 2)
                    )
                if !teleprompterFullScreen {
                    functionBar(iconRotation: .degrees(-rotation.degrees))
                        .frame(width: breadth, height: toolbarHeight)
                        .rotationEffect(rotation)
                        .position(center(margin + previewLength + toolbarSpacing + toolbarHeight / 2))
                }
            }
            .onChange(of: !landscape && !teleprompterFullScreen ? safe.bottom : nil, initial: true) { _, inset in
                if let inset { portraitBottomInset = inset }
            }
        }
        .background { Color.black.ignoresSafeArea() }
        .foregroundStyle(.white)
    }

    private func captureStage(size: CGSize, rotation: Angle, controlsOnLeft: Bool) -> some View {
        let landscape = rotation != .zero
        let uprightRotation = Angle.degrees(-rotation.degrees)
        let shutterSize: CGFloat = 78
        let shutterInset: CGFloat = 16
        let shutterSpace = shutterSize + shutterInset + 10
        let shutterAlignment: Alignment = landscape ? (controlsOnLeft ? .leading : .trailing) : .bottom
        let shutterEdge: Edge.Set = landscape ? (controlsOnLeft ? .leading : .trailing) : .bottom
        let timerAlignment: Alignment = if !showsTeleprompter { .top }
            else if landscape { controlsOnLeft ? .topLeading : .topTrailing }
            else { .bottomTrailing }

        return ZStack {
            Color(white: 0.08)
            if !teleprompterFullScreen && (usesWiFi ? model.mode != nil : camera.unavailable == nil) {
                CameraPreview(
                    session: usesWiFi ? model.previewSession : camera.session,
                    mirrored: usesWiFi ? model.mode?.mirrored == true : camera.facing == .front,
                    gravity: .resizeAspect
                )
                .id(usesWiFi)
                .clipped()
                .accessibilityHidden(true)
            }

            if showsTeleprompter {
                VStack(spacing: 6) {
                    TeleprompterView(
                        isFullScreen: $teleprompterFullScreen, recording: isRecording,
                        preparingRecording: preparingRecording,
                        uprightRotation: uprightRotation
                    ) {
                        let (title, symbol) = recordingLabel
                        PromptRecordingButton(
                            title: title, symbol: symbol, enabled: canToggleRecording,
                            countdown: recordingCountdown, iconRotation: uprightRotation, action: toggleRecording
                        )
                    }
                    if !teleprompterFullScreen {
                        if usesWiFi, model.cameraFailed {
                            cameraStatus("相机不可用", symbol: "video.slash")
                        } else if !usesWiFi {
                            if let unavailable = camera.unavailable { cameraUnavailable(unavailable) }
                        }
                    }
                }
                .padding(.bottom, teleprompterFullScreen ? 0 : shutterSpace)
                .frame(width: landscape ? size.height : size.width, height: landscape ? size.width : size.height)
                .rotationEffect(rotation)
                .frame(width: size.width, height: size.height)
            } else {
                cameraAvailability
            }
        }
        .overlay(alignment: timerAlignment) {
            if !teleprompterFullScreen, let start = recordingStartedAt {
                Text(start, style: .timer)
                    .monospacedDigit()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.red.opacity(0.85), in: Capsule())
                    .accessibilityLabel("录制时长")
                    .padding(12)
            }
        }
        // Keep transient save messages out of the teleprompter's layout.
        .overlay(alignment: .bottom) {
            if !teleprompterFullScreen && !usesWiFi {
                recordingFeedback
                    .padding(.bottom, landscape ? 10 : shutterSpace)
            }
        }
        .overlay(alignment: shutterAlignment) {
            if !teleprompterFullScreen {
                shutter(size: shutterSize)
                    .padding(shutterEdge, shutterInset)
            }
        }
    }

    @ViewBuilder private var cameraAvailability: some View {
        if usesWiFi {
            if model.cameraFailed {
                cameraStatus("相机不可用", symbol: "video.slash")
            } else if model.mode == nil {
                ProgressView()
            }
        } else if !camera.isReady && !camera.isBusy {
            if let unavailable = camera.unavailable {
                cameraUnavailable(unavailable)
            } else {
                ProgressView().accessibilityLabel("相机准备中")
            }
        }
    }

    private func functionBar(iconRotation: Angle) -> some View {
        HStack(spacing: 10) {
            wifiButton(iconRotation: iconRotation)
            Spacer(minLength: 0)
            cameraIcon(
                showsTeleprompter ? "关闭提词器" : "开启提词器",
                symbol: "text.alignleft", selected: showsTeleprompter, iconRotation: iconRotation
            ) {
                showsTeleprompter.toggle()
            }
            cameraIcon("翻转相机", symbol: "camera.rotate", iconRotation: iconRotation) {
                if usesWiFi { model.requestCameraFlip() }
                else { camera.flip() }
            }
            .disabled(usesWiFi ? !model.canFlip : (!camera.isReady || camera.isBusy))
        }
        .padding(.horizontal, 18)
    }

    private func wifiButton(iconRotation: Angle) -> some View {
        let status = if model.isSearching { "查找中" }
            else if let host = model.endpoint { model.connected ? PhoneModel.name(host) : "连接中" }
            else { "未连接" }
        let action = if model.isSearching { "取消查找" }
            else if usesWiFi { "断开 WiFi 摄像头" }
            else { "WiFi 摄像头" }
        let symbol = usesWiFi && model.connected ? "wifi.circle.fill" : "wifi"

        return cameraIcon(
            action, symbol: symbol, selected: model.isSearching || usesWiFi,
            iconRotation: iconRotation, action: toggleWiFi
        )
        .disabled(usesWiFi ? !model.canDisconnect : camera.isBusy)
        .accessibilityValue(status)
    }

    private func shutter(size: CGFloat) -> some View {
        Button(action: toggleRecording) {
            ZStack {
                Circle()
                    .fill(.black.opacity(0.38))
                    .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                    .frame(width: size, height: size)
                if let countdown = recordingCountdown {
                    Circle()
                        .fill(.red)
                        .frame(width: size - 14, height: size - 14)
                        .overlay {
                            Text("\(countdown)")
                                .font(.system(size: size * 0.64, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                        }
                } else if showsRecordingProgress {
                    ProgressView().tint(.white)
                } else {
                    let stop = isRecording || (usesWiFi && model.recordingAction == .stop)
                    let diameter = stop ? size * 0.43 : size - 14
                    RoundedRectangle(cornerRadius: stop ? 7 : diameter / 2)
                        .fill(.red)
                        .frame(width: diameter, height: diameter)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!canToggleRecording)
        .opacity(canToggleRecording || showsRecordingProgress ? 1 : 0.45)
        .accessibilityLabel(recordingLabel.0)
    }

    private func toggleRecording() {
        if usesWiFi { model.requestRecordingAction() }
        else { camera.toggleRecording() }
    }

    private var canToggleRecording: Bool {
        if usesWiFi { return model.connected && model.recordingAction != nil && !model.awaitingControl }
        return !model.isSearching && (camera.countdown != nil || camera.isRecording || (camera.isReady && !camera.isBusy))
    }

    private var showsRecordingProgress: Bool {
        if usesWiFi {
            if model.awaitingControl { return true }
            if case .saving = model.recordingControl { return true }
            if case .preparing = model.recordingControl { return !model.cameraFailed }
            return false
        }
        return camera.phase == .starting || camera.phase == .saving
    }

    private var recordingStartedAt: Date? {
        if usesWiFi { return model.recordingStartedAt }
        if case let .recording(start) = camera.phase { return start }
        return nil
    }

    private var localRecordingLabel: (String, String) {
        switch camera.phase {
        case .idle: camera.isReady ? ("录制", "record.circle") : ("相机未就绪", "video")
        case let .countdown(seconds): ("取消 \(seconds)", "xmark")
        case .starting: ("正在开始…", "ellipsis")
        case .recording: ("停止录制", "stop.fill")
        case .saving: ("保存中…", "ellipsis")
        }
    }

    @ViewBuilder private var recordingFeedback: some View {
        if camera.phase == .saving {
            cameraStatus("正在保存…", symbol: "ellipsis")
        } else if !camera.isBusy && camera.pendingCount > 0 {
            Button(action: camera.retrySaving) {
                cameraStatus("保存到相册（\(camera.pendingCount)）", symbol: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .disabled(model.isSearching)
        } else if camera.didSaveToPhotos && !camera.isBusy {
            cameraStatus("已保存到相册", symbol: "checkmark")
                .task {
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled { camera.clearSavedMessage() }
                }
        }
    }

    private func cameraStatus(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .foregroundStyle(.white)
            .background(.black.opacity(0.78), in: Capsule())
    }

    private func cameraUnavailable(_ message: String) -> some View {
        VStack(spacing: 8) {
            Text(message)
                .font(.footnote)
                .multilineTextAlignment(.center)
            if camera.needsCameraPermissions {
                Button("打开设置", action: openSettings)
                    .buttonStyle(.bordered)
            } else {
                Button("重试", action: camera.prepare)
                    .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 16)
    }

    private func cameraIcon(
        _ title: String, symbol: String, selected: Bool = false,
        iconRotation: Angle, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .rotationEffect(iconRotation)
                .frame(width: 46, height: 46)
                .foregroundStyle(selected ? Color.cyan : Color.white)
                .background(selected ? Color.cyan.opacity(0.16) : Color(white: 0.12), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var recordingCountdown: Int? {
        if !usesWiFi { return camera.countdown }
        if case let .countdown(seconds) = model.recordingControl { return seconds }
        return nil
    }

    private var preparingRecording: Bool {
        if !usesWiFi { return camera.countdown != nil || camera.phase == .starting }
        switch model.recordingControl {
        case .countdown, .starting: return true
        default: return false
        }
    }

    private var recordingLabel: (String, String) {
        guard usesWiFi else { return localRecordingLabel }
        if model.awaitingControl { return ("正在请求…", "ellipsis") }
        switch model.recordingControl {
        case .ready: return ("录制", "record.circle")
        case let .countdown(seconds): return ("取消 \(seconds)", "xmark")
        case .starting, .recording: return ("停止录制", "stop.fill")
        case .saving: return ("保存中…", "ellipsis")
        case .preparing: return (model.cameraFailed ? "相机不可用" : "相机准备中", "video")
        case nil:
            if !model.connected { return ("连接中…", "ellipsis") }
            if model.mode != nil { return ("请更新 Mac", "arrow.down.circle") }
            return ("相机未就绪", "video")
        }
    }
}

private struct CameraOrientationObserver: UIViewRepresentable {
    @Binding var orientation: UIInterfaceOrientation

    func makeUIView(context: Context) -> ObserverView { ObserverView() }

    func updateUIView(_ view: ObserverView, context: Context) {
        view.onOrientation = { if orientation != $0 { orientation = $0 } }
        view.reportOrientation()
    }

    final class ObserverView: UIView {
        var onOrientation: ((UIInterfaceOrientation) -> Void)?
        private var observation: NSKeyValueObservation?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observation = window?.windowScene?.observe(\.effectiveGeometry, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.reportOrientation() }
            }
            reportOrientation()
        }

        func reportOrientation() {
            guard let scene = window?.windowScene else { return }
            let orientation = scene.effectiveGeometry.interfaceOrientation
            DispatchQueue.main.async { [weak self] in self?.onOrientation?(orientation) }
        }
    }
}

private struct PromptRecordingButton: View {
    let title: String
    let symbol: String
    let enabled: Bool
    var countdown: Int?
    let iconRotation: Angle
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let countdown {
                    Text("\(countdown)")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .monospacedDigit()
                } else {
                    Image(systemName: symbol)
                }
            }
            .rotationEffect(iconRotation)
            .font(.footnote.weight(.semibold))
            .lineLimit(1)
            .frame(minWidth: 44, minHeight: 44)
            .foregroundStyle(enabled ? Color.white : Color.white.opacity(0.75))
            .background(enabled ? Color(red: 0.77, green: 0.13, blue: 0.19) : Color.black.opacity(0.76), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(title)
    }
}
