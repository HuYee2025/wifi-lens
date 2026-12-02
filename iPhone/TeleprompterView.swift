import AVFoundation
import SwiftUI

struct TeleprompterView<RecordingButton: View>: View {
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
    @GestureState private var heightDrag: CGFloat?
    @State private var sheet: Sheet?
    @State private var playback = Playback.paused
    @State private var reset = 0

    @Binding var isFullScreen: Bool
    let recording: Bool
    var preparingRecording = false
    var uprightRotation: Angle = .zero
    @ViewBuilder let recordingButton: () -> RecordingButton

    private enum Sheet: String, Identifiable {
        case script, settings
        var id: Self { self }
    }

    private enum Playback {
        case paused, waiting, playing

        var buttonTitle: String {
            switch self {
            case .paused: "播放提词"
            case .waiting: "取消播放"
            case .playing: "暂停提词"
            }
        }
    }

    private var characterCount: Int { script.count(where: { !$0.isWhitespace }) }

    var body: some View {
        GeometryReader { geometry in
            let availableHeight = geometry.size.height
            // Leave room for the 44-point control row and its spacing.
            let maximum = max(0, availableHeight - 54)
            let limits = min(112, maximum)...maximum
            let baseHeight = min(limits.upperBound, max(limits.lowerBound, availableHeight * CGFloat(portraitHeight)))
            let height = min(limits.upperBound, max(limits.lowerBound, baseHeight + (heightDrag ?? 0)))
            VStack(spacing: isFullScreen ? 0 : 10) {
                reader
                    .frame(height: isFullScreen ? nil : height)
                    .frame(maxWidth: .infinity, maxHeight: isFullScreen ? .infinity : nil)
                playbackBar(
                    resizeHandle: resizeHandle(height: baseHeight, availableHeight: availableHeight, limits: limits) {
                        portraitHeight = $0
                    }
                )
            }
            .frame(maxWidth: isFullScreen ? .infinity : 580)
            .padding(.horizontal, isFullScreen ? 0 : 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .coordinateSpace(name: "teleprompter")
        .background {
            if isFullScreen { palette.background.ignoresSafeArea() }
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
        .onChange(of: recording, initial: true) { _, recording in
            if recording { reset += 1 }
            playback = recording && !script.isEmpty ? .playing : .paused
        }
        .onChange(of: preparingRecording, initial: true) { _, preparing in
            if preparing && !recording {
                playback = .paused
                reset += 1
            }
        }
        .onChange(of: script) {
            reset += 1
            playback = .paused
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active && playback == .waiting { playback = .paused }
        }
        .task(id: playback) {
            guard playback == .waiting else { return }
            do {
                try await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, playback == .waiting else { return }
                playback = .playing
            } catch {}
        }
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
                        .rotationEffect(uprightRotation)
                        .padding(14)
                }
                .tint(palette.foreground)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geometry in
                    let size = geometry.size
                    let sideways = uprightRotation != .zero
                    TeleprompterReader(
                        script: script, font: font, color: palette.textColor, lineSpacing: lineSpacing,
                        seconds: Double(characterCount) / speed * 60,
                        playing: playback == .playing && (!preparingRecording || recording)
                            && sheet == nil && heightDrag == nil && scenePhase == .active,
                        loops: loops, reset: reset, onPause: { playback = .paused }
                    )
                    .overlay(alignment: .top) {
                        if showsGuide {
                            readingGuide(top: TeleprompterReader.textTopInset + ceil(font.lineHeight) + min(lineSpacing / 2, 5))
                        }
                    }
                    .frame(width: sideways ? size.height : size.width, height: sideways ? size.width : size.height)
                    .rotationEffect(uprightRotation)
                    .position(x: size.width / 2, y: size.height / 2)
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
        HStack(spacing: isFullScreen ? 6 : 4) {
            iconButton("回到开头", systemImage: "backward.end") {
                reset += 1
            }
            .disabled(script.isEmpty)
            iconButton("编辑台词", systemImage: "square.and.pencil") { sheet = .script }
            Button {
                playback = playback == .paused ? .waiting : .paused
            } label: {
                Label(playback.buttonTitle, systemImage: playback == .paused ? "play.fill" : "pause.fill")
                    .labelStyle(.iconOnly)
                    .rotationEffect(uprightRotation)
                    .frame(width: 44, height: 44)
                    .background(.cyan, in: Circle())
                    .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
            .disabled(script.isEmpty || (preparingRecording && !recording))
            .opacity(script.isEmpty ? 0.42 : 1)
            if isFullScreen {
                iconButton("提词设置", systemImage: "slider.horizontal.3") { sheet = .settings }
                Spacer(minLength: 0)
                recordingButton()
                iconButton("退出全屏", systemImage: "arrow.down.right.and.arrow.up.left") { isFullScreen = false }
            } else {
                resizeHandle
                Spacer(minLength: 0)
                iconButton("提词设置", systemImage: "slider.horizontal.3") { sheet = .settings }
                iconButton("全屏提词", systemImage: "arrow.up.left.and.arrow.down.right") { isFullScreen = true }
            }
        }
        .padding(.horizontal, isFullScreen ? 12 : 0)
        .foregroundStyle(.white)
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
            .rotationEffect(uprightRotation)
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
                .rotationEffect(uprightRotation)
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

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let mirrored: Bool
    var gravity: AVLayerVideoGravity = .resizeAspectFill

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.videoGravity = gravity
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
            guard let scene = window?.windowScene, let connection = previewLayer.connection,
                  let input = connection.inputPorts.first?.input as? AVCaptureDeviceInput else { return }
            connection.setCameraOrientation(scene.cameraOrientation, device: input.device, previewLayer: previewLayer)
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = mirrored
            }
        }
    }
}

#Preview("空提词器") {
    TeleprompterView(isFullScreen: .constant(false), recording: false) { EmptyView() }
        .preferredColorScheme(.dark)
}

#Preview("全屏提词器") {
    TeleprompterView(isFullScreen: .constant(true), recording: false) { EmptyView() }
        .preferredColorScheme(.dark)
}
