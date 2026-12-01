import SwiftUI

@main
struct PhoneApp: App {
    var body: some Scene {
        WindowGroup { PhoneView() }
    }
}

private struct PhoneView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var model = PhoneModel()
    @State private var darkened = false
    @State private var showsTeleprompter = false
    @State private var teleprompterFullScreen = false
    @AppStorage("autoDarkenDuringRecording") private var autoDarkenDuringRecording = true

    private var shouldDarken: Bool {
        autoDarkenDuringRecording && !showsTeleprompter && model.connected
            && model.recording && scenePhase != .background
    }

    private var showsPowerSavingScreen: Bool { shouldDarken && darkened }

    private var hidesSystemUI: Bool {
        showsPowerSavingScreen || (showsTeleprompter && teleprompterFullScreen)
    }

    var body: some View {
        Group {
            if showsTeleprompter {
                TeleprompterView(isFullScreen: $teleprompterFullScreen, model: model) {
                    teleprompterFullScreen = false
                    showsTeleprompter = false
                }
            } else {
                connectionScreen
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
        .defersSystemGestures(on: model.recording ? .bottom : [])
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
        .task { model.browse() }
        .onAppear { UIDevice.current.beginGeneratingDeviceOrientationNotifications() }
        .onDisappear { UIDevice.current.endGeneratingDeviceOrientationNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            model.reportOrientation()
        }
        .task(id: shouldDarken) {
            guard shouldDarken else {
                darkened = false
                return
            }
            do {
                try await Task.sleep(for: .seconds(60))
                if !Task.isCancelled, shouldDarken { darkened = true }
            } catch {}
        }
        .onChange(of: darkened) { _, darkened in
            #if DEBUG
            print("Power saving screen: \(darkened ? "on" : "off") at \(Date().timeIntervalSince1970)")
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if model.localNetworkDenied { model.retry() }
                else { model.browse() }
            }
            if phase == .background { model.stop() }
        }
        .onChange(of: model.connected || showsTeleprompter) { _, keepAwake in
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
    }

    private var connectionScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Image(systemName: "video")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundStyle(.cyan)
                    .accessibilityHidden(true)

                Text("WiFi 镜头").font(.largeTitle.bold())
                Text(model.status).foregroundStyle(.secondary)

                Button {
                    showsTeleprompter = true
                } label: {
                    Label("提词器", systemImage: "text.alignleft")
                }
                .buttonStyle(.bordered)

                Toggle(isOn: $autoDarkenDuringRecording) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("录制 1 分钟后省电息屏")
                        Text("提词器打开时保持亮屏")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if model.connected {
                    if let mode = model.mode {
                        Text("\(mode.dimensions) · 30 fps")
                            .font(.title3.monospacedDigit())
                    }
                    Button("断开连接", role: .destructive) { model.disconnect() }
                        .buttonStyle(.bordered)
                } else if model.localNetworkDenied {
                    Button("打开设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("重新查找") { model.retry() }
                        .buttonStyle(.bordered)
                } else {
                    ForEach(model.hosts, id: \.endpoint) { host in
                        Button {
                            Task { await model.connect(host.endpoint) }
                        } label: {
                            Label(PhoneModel.name(host.endpoint), systemImage: "laptopcomputer")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if model.hosts.isEmpty {
                        Text("打开 Mac 上的「WiFi 镜头」，并将两台设备接入同一 Wi-Fi。")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: 440, alignment: .leading)
            .padding(30)
            .padding(.top, 32)
        }
    }
}
