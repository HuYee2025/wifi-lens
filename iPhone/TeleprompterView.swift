import AVFoundation
import SwiftUI

struct TeleprompterView: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("teleprompter.script") private var script = ""
    @AppStorage("teleprompter.speed") private var speed = 180.0
    @AppStorage("teleprompter.fontSize") private var fontSize = 36.0
    @AppStorage("teleprompter.lineSpacing") private var lineSpacing = 0.0
    @AppStorage("teleprompter.palette") private var palette = TeleprompterPalette.white
    @AppStorage("teleprompter.opacity") private var opacity = 0.72
    @AppStorage("teleprompter.loop") private var loops = false
    @AppStorage("teleprompter.guide") private var showsGuide = false
    @AppStorage("teleprompter.portraitHeight") private var portraitHeight = 0.46
    @AppStorage("teleprompter.landscapeHeight") private var landscapeHeight = 0.58
    @GestureState private var heightDrag: CGFloat?
    @State private var sheet: Sheet?
    @State private var playing = false
    @State private var reset = 0

    @Binding var isFullScreen: Bool
    let model: PhoneModel
    let close: () -> Void

    private enum Sheet: String, Identifiable {
        case script, settings
        var id: Self { self }
    }

    private var characterCount: Int { script.count(where: { !$0.isWhitespace }) }

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let preferredHeight = landscape ? $landscapeHeight : $portraitHeight
            let availableHeight = geometry.size.height
            // Leave room for both 44-point control rows and their spacing.
            let maximum = max(0, availableHeight - 108)
            let limits = min(112, maximum)...maximum
            let baseHeight = min(limits.upperBound, max(limits.lowerBound, availableHeight * CGFloat(preferredHeight.wrappedValue)))
            let height = min(limits.upperBound, max(limits.lowerBound, baseHeight + (heightDrag ?? 0)))
            VStack(spacing: isFullScreen ? 0 : 10) {
                if !isFullScreen { header }
                reader
                    .frame(height: isFullScreen ? nil : height)
                    .frame(maxWidth: .infinity, maxHeight: isFullScreen ? .infinity : nil)
                playbackBar(
                    resizeHandle: resizeHandle(height: baseHeight, availableHeight: availableHeight, limits: limits) {
                        preferredHeight.wrappedValue = $0
                    }
                )
            }
            .frame(maxWidth: isFullScreen ? .infinity : 580)
            .padding(.horizontal, isFullScreen ? 0 : 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .coordinateSpace(name: "teleprompter")
        .background {
            ZStack {
                if isFullScreen {
                    palette.background
                } else {
                    Color.black
                }
                if !isFullScreen, let mode = model.mode {
                    TeleprompterCameraPreview(session: model.previewSession, mirrored: mode.mirrored)
                        .accessibilityHidden(true)
                }
            }
            .ignoresSafeArea()
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .script:
                TeleprompterEditor(script: $script, draft: script)
            case .settings:
                TeleprompterSettings(
                    speed: $speed, fontSize: $fontSize, lineSpacing: $lineSpacing,
                    palette: $palette, opacity: $opacity,
                    loops: $loops, showsGuide: $showsGuide, characterCount: characterCount
                )
            }
        }
        .onChange(of: model.recording, initial: true) { _, recording in
            if recording { reset += 1 }
            playing = recording && !script.isEmpty
        }
        .onChange(of: script) {
            reset += 1
            playing = false
        }
        .alert("录制未完成", isPresented: Binding(
            get: { model.recordingError != nil },
            set: { if !$0 { model.recordingError = nil } }
        )) {
            Button("好", role: .cancel) { model.recordingError = nil }
        } message: {
            Text(model.recordingError ?? "")
        }
    }

    private var header: some View {
        ZStack {
            Text("提词器")
                .font(.headline)
                .padding(.vertical, 7)
                .padding(.horizontal, 14)
                .background(.black.opacity(0.76), in: Capsule())
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                iconButton("返回", systemImage: "chevron.left", action: close)
                Spacer()
                iconButton("提词设置", systemImage: "slider.horizontal.3") { sheet = .settings }
                iconButton("全屏提词", systemImage: "arrow.up.left.and.arrow.down.right") { isFullScreen = true }
            }
        }
        .foregroundStyle(.white)
    }

    private var reader: some View {
        let font = UIFont.systemFont(ofSize: fontSize, weight: .medium)

        return ZStack {
            if !isFullScreen {
                RoundedRectangle(cornerRadius: 18)
                    .fill(palette.background.opacity(opacity))
                    .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(palette.foreground.opacity(0.18)) }
            }
            if script.isEmpty {
                Button { sheet = .script } label: {
                    Label("添加台词", systemImage: "square.and.pencil")
                        .font(.headline)
                        .padding(14)
                }
                .tint(palette.foreground)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TeleprompterReader(
                    script: script, font: font, color: palette.textColor, lineSpacing: lineSpacing,
                    seconds: Double(characterCount) / speed * 60,
                    playing: playing && sheet == nil && heightDrag == nil && scenePhase == .active, loops: loops,
                    reset: reset, onPause: { playing = false }
                )
                .overlay(alignment: .top) {
                    if showsGuide {
                        readingGuide(top: TeleprompterReader.textTopInset + ceil(font.lineHeight) + min(lineSpacing / 2, 5))
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: isFullScreen ? 0 : 18))
    }

    private func readingGuide(top: CGFloat) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "chevron.right")
            Rectangle().frame(height: 2)
            Image(systemName: "chevron.left")
        }
        .font(.system(size: 11, weight: .heavy))
        .foregroundStyle(Color(red: 0.23, green: 0.91, blue: 0.36))
        .shadow(color: .black.opacity(0.9), radius: 1)
        .padding(.horizontal, 6)
        .padding(.top, top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func playbackBar(resizeHandle: some View) -> some View {
        HStack(spacing: 6) {
            iconButton("回到开头", systemImage: "backward.end") {
                reset += 1
            }
            .disabled(script.isEmpty)
            iconButton("编辑台词", systemImage: "square.and.pencil") { sheet = .script }
            Button {
                playing.toggle()
            } label: {
                Label(playing ? "暂停提词" : "播放提词", systemImage: playing ? "pause.fill" : "play.fill")
                    .labelStyle(.iconOnly)
                    .frame(width: 48, height: 44)
                    .background(.cyan, in: Capsule())
                    .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
            .disabled(script.isEmpty)
            .opacity(script.isEmpty ? 0.42 : 1)
            if isFullScreen {
                iconButton("提词设置", systemImage: "slider.horizontal.3") { sheet = .settings }
                Spacer(minLength: 0)
                if model.connected { recordingButton(compact: true) }
                iconButton("退出全屏", systemImage: "arrow.down.right.and.arrow.up.left") { isFullScreen = false }
            } else {
                resizeHandle
                Spacer(minLength: 0)
                recordingButton(compact: false)
            }
        }
        .padding(.horizontal, isFullScreen ? 12 : 0)
        .foregroundStyle(.white)
    }

    private func recordingButton(compact: Bool) -> some View {
        let (title, symbol) = recordingButtonLabel
        let enabled = model.connected && model.recordingAction != nil && !model.awaitingRecordingControl
        return Button(action: model.requestRecordingAction) {
            Group {
                if compact {
                    if case let .countdown(seconds) = model.recordingControl {
                        Text("\(seconds)").monospacedDigit()
                    } else {
                        Image(systemName: symbol)
                    }
                } else {
                    Label(title, systemImage: symbol).padding(.horizontal, 10)
                }
            }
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

    private var recordingButtonLabel: (String, String) {
        if model.awaitingRecordingControl { return ("正在请求…", "ellipsis") }
        switch model.recordingControl {
        case .ready: return ("录制", "record.circle")
        case let .countdown(seconds): return ("取消 \(seconds)", "xmark")
        case .starting, .recording: return ("停止录制", "stop.fill")
        case .saving: return ("保存中…", "ellipsis")
        case .preparing: return ("相机准备中", "video")
        case nil:
            if !model.connected { return ("未连接 Mac", "video") }
            if model.mode != nil { return ("请更新 Mac", "arrow.down.circle") }
            return ("连接中…", "ellipsis")
        }
    }

    private func resizeHandle(
        height: CGFloat, availableHeight: CGFloat, limits: ClosedRange<CGFloat>,
        save: @escaping (Double) -> Void
    ) -> some View {
        let heightPercent = Int((height * 100 / max(1, availableHeight)).rounded())

        func saveHeight(change: CGFloat) {
            guard availableHeight > 0 else { return }
            let adjusted = min(limits.upperBound, max(limits.lowerBound, height + change))
            save(Double(adjusted / availableHeight))
        }

        return Image(systemName: "arrow.up.and.down")
            .frame(width: 44, height: 44)
            .background { Circle().fill(Color.black.opacity(0.76)) }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named("teleprompter"))
                    .updating($heightDrag) { value, drag, _ in drag = value.translation.height }
                    .onEnded { saveHeight(change: $0.translation.height) }
            )
            .accessibilityLabel("台词框高度")
            .accessibilityValue("\(heightPercent)%")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: saveHeight(change: 28)
                case .decrement: saveHeight(change: -28)
                @unknown default: break
                }
            }
    }

    private func iconButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.76), in: Circle())
        }
        .buttonStyle(.plain)
    }
}

private enum TeleprompterPalette: String, CaseIterable {
    case white, yellow, dark

    var label: String {
        switch self {
        case .white: "白字黑底"
        case .yellow: "黄字黑底"
        case .dark: "黑字白底"
        }
    }

    var textColor: UIColor {
        switch self {
        case .white: .white
        case .yellow: UIColor(red: 1, green: 0.89, blue: 0.46, alpha: 1)
        case .dark: .black
        }
    }

    var foreground: Color { Color(uiColor: textColor) }
    var background: Color { self == .dark ? .white : .black }
}

private struct TeleprompterEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var script: String
    @State var draft: String

    var body: some View {
        NavigationStack {
            TextEditor(text: $draft)
                .font(.body)
                .accessibilityLabel("台词")
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .navigationTitle("编辑台词")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            script = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                            dismiss()
                        }
                    }
                }
        }
    }
}

private struct TeleprompterSettings: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var speed: Double
    @Binding var fontSize: Double
    @Binding var lineSpacing: Double
    @Binding var palette: TeleprompterPalette
    @Binding var opacity: Double
    @Binding var loops: Bool
    @Binding var showsGuide: Bool
    let characterCount: Int

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("滚动速度", value: "\(Int(speed)) 字/分钟")
                    Slider(value: $speed, in: 60...420, step: 10) { Text("滚动速度") }
                        .accessibilityValue("\(Int(speed)) 字/分钟")
                    Toggle("循环播放", isOn: $loops)
                } footer: {
                    if characterCount > 0 {
                        let seconds = max(1, Int((Double(characterCount) / speed * 60).rounded()))
                        Text("预计读完 \(seconds / 60) 分 \(seconds % 60) 秒")
                    }
                }
                Section {
                    LabeledContent("字号", value: "\(Int(fontSize))")
                    Slider(value: $fontSize, in: 20...64, step: 1) { Text("字号") }
                        .accessibilityValue("\(Int(fontSize))")
                    LabeledContent("行距", value: "\(Int(lineSpacing)) 点")
                    Slider(value: $lineSpacing, in: 0...32, step: 1) { Text("行距") }
                        .accessibilityValue("\(Int(lineSpacing)) 点")
                    Picker("配色", selection: $palette) {
                        ForEach(TeleprompterPalette.allCases, id: \.self) { palette in
                            Text(palette.label).tag(palette)
                        }
                    }
                    LabeledContent("背景不透明度", value: opacity.formatted(.percent.precision(.fractionLength(0))))
                    Slider(value: $opacity, in: 0.4...1, step: 0.01) { Text("背景不透明度") }
                    Toggle("阅读提示线", isOn: $showsGuide)
                }
            }
            .navigationTitle("提词设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private struct TeleprompterCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let mirrored: Bool

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.session = session
        view.didStartRunning = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.didStartRunningNotification, object: session, queue: nil
        ) { [weak view] _ in
            DispatchQueue.main.async { [weak view] in view?.setNeedsLayout() }
        }
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        view.mirrored = mirrored
        view.setNeedsLayout()
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var mirrored = false
        var didStartRunning: NSObjectProtocol?

        deinit {
            if let didStartRunning { NotificationCenter.default.removeObserver(didStartRunning) }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            updateConnection()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateConnection()
        }

        private func updateConnection() {
            guard let scene = window?.windowScene, let connection = previewLayer.connection else { return }
            let interfaceOrientation: UIInterfaceOrientation
            if #available(iOS 26.0, *) { interfaceOrientation = scene.effectiveGeometry.interfaceOrientation }
            else { interfaceOrientation = scene.interfaceOrientation }
            guard let orientation = AVCaptureVideoOrientation(rawValue: interfaceOrientation.rawValue) else { return }

            if #available(iOS 27.0, *) {
                if let input = connection.inputPorts.first?.input as? AVCaptureDeviceInput {
                    let coordinator = AVCaptureDevice.RotationCoordinator(device: input.device, previewLayer: previewLayer)
                    let angle = coordinator.videoRotationAngleRelative(toDeviceOrientation: orientation)
                    if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
                }
            } else if connection.isVideoOrientationSupported {
                connection.videoOrientation = orientation
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = mirrored
            }
        }
    }
}

#Preview("空提词器") {
    TeleprompterView(isFullScreen: .constant(false), model: PhoneModel(), close: {})
        .preferredColorScheme(.dark)
}

#Preview("全屏提词器") {
    TeleprompterView(isFullScreen: .constant(true), model: PhoneModel(), close: {})
        .preferredColorScheme(.dark)
}
