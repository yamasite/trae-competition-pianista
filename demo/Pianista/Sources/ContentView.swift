import SwiftUI

/// 父视图 ↔ Coordinator 的桥：让 SwiftUI 按钮可以调用到 ARPianoView 内部的 Coordinator。
@MainActor
final class ARBridge: ObservableObject {
    var onRequestCapture: (() -> Void)?

    func requestCapture() {
        onRequestCapture?()
    }
}

/// 顶层场景模式：
///   - flatSim：纯 2D 平面模拟（最快、对设备零要求）
///   - arSim：模拟器/桌面上的"伪 AR"——RealityKit 3D 房间背景 + 2D 钢琴 + 音游
///   - arReal：真机 AR——ARKit 平面检测 + VLM 校准锚到真琴上
enum AppMode {
    case flatSim
    case arSim
    case arReal
}

/// 应用阶段：欢迎页 / 练习中
enum AppStage {
    case welcome
    case practicing
}

struct ContentView: View {
    @StateObject private var session = PracticeSession()
    @StateObject private var calibration = CalibrationState()
    @StateObject private var bridge = ARBridge()
    @StateObject private var songStore = SongStore()
    @StateObject private var arSimAlignment = ARSimAlignment()
    @StateObject private var fingerTracker = FingerTracker()
#if DEBUG
    @StateObject private var fingerDriver = SimulatedFingerDriver()
    @State private var showFingerDebug = false
#endif
    @State private var mode: AppMode = .flatSim
    @State private var stage: AppStage = .welcome
    @State private var pendingSong: Song?

    /// 真正部署时通过环境变量 PIANISTA_VLM_KEY（必填）和 PIANISTA_VLM_MODEL（可选）注入。
    /// 默认走火山方舟（Ark）+ 豆包视觉模型。
    private let calibrator: VisionCalibrator = OpenAICompatibleCalibrator(
        apiKey: ProcessInfo.processInfo.environment["PIANISTA_VLM_KEY"] ?? "REPLACE_ME"
    )

    var body: some View {
        ZStack {
            switch stage {
            case .welcome:
                WelcomeView(songStore: songStore,
                            selectedMode: $mode,
                            selectedSong: $pendingSong,
                            onStart: startPractice)
                    .transition(.opacity)
            case .practicing:
                practicingLayer
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: stage)
        .onAppear {
            // 初始默认选第一首，进入欢迎页就有"开始"可点
            if pendingSong == nil, let first = songStore.songs.first {
                pendingSong = first
            }
        }
        .onDisappear { session.stop() }
    }

    // MARK: - 练习界面层

    private var practicingLayer: some View {
        ZStack {
            switch mode {
            case .arReal:
                ARPianoView(session: session,
                            calibration: calibration,
                            fingerTracker: fingerTracker,
                            calibrator: calibrator,
                            bridge: bridge)
                    .ignoresSafeArea()
            case .arSim:
                SimulatorView(session: session,
                              backdrop: .ar3D,
                              alignment: arSimAlignment,
                              calibrator: calibrator)
                    .ignoresSafeArea()
            case .flatSim:
                SimulatorView(session: session,
                              backdrop: .flat,
                              alignment: arSimAlignment)
                    .ignoresSafeArea()
            }

            HUDOverlay(session: session,
                       calibration: calibration,
                       songStore: songStore,
                       fingerTracker: fingerTracker,
                       mode: $mode,
                       onCalibrateTap: { bridge.requestCapture() },
                       onBackHome: backToWelcome)
                .id(pendingSong?.id ?? UUID())

#if DEBUG
            // 模拟器上验证 FingerTracker 的按下/释放逻辑：指尖可视化 + 控制面板
            if showFingerDebug {
                FingerTipsOverlay(fingerTracker: fingerTracker)
                    .allowsHitTesting(false)
            }
            VStack {
                HStack {
                    Spacer()
                    Button {
                        showFingerDebug.toggle()
                    } label: {
                        Image(systemName: "hand.point.up.braille.fill")
                            .font(.system(size: 16, weight: .bold))
                            .padding(10)
                            .background(showFingerDebug ? Color.cyan : Color.black.opacity(0.5),
                                        in: Circle())
                            .foregroundStyle(.white)
                    }
                    .padding(.top, 60)
                    .padding(.trailing, 16)
                }
                Spacer()
            }
            if showFingerDebug {
                VStack {
                    Spacer()
                    HStack {
                        FingerTrackerDebugPanel(driver: fingerDriver,
                                                fingerTracker: fingerTracker)
                            .padding(.leading, 16)
                            .padding(.bottom, 40)
                        Spacer()
                    }
                }
            }
#endif
        }
        .onChange(of: calibration.phase) { _, newPhase in
            guard mode == .arReal else { return }
            switch newPhase {
            case .ready: session.startChartClock()
            case .planeReady, .capturing, .searchingPlane, .failed:
                session.pauseChartClock()
            }
        }
        .onChange(of: mode, initial: true) { _, newMode in
            // AR 实景：玩家弹真琴（自带声音），合成器静音；模拟模式：合成器负责发声。
            // 用 initial: true 确保首次进入 practicing 层就生效，不必等切换。
            session.soundEnabled = (newMode != .arReal)
            switch newMode {
            case .arReal:
                if case .ready = calibration.phase {
                    session.startChartClock()
                } else {
                    session.pauseChartClock()
                }
            case .arSim, .flatSim:
                session.pauseChartClock()
            }
        }
    }

    // MARK: - 阶段切换

    private func startPractice() {
        guard let song = pendingSong else { return }
        session.selectSong(song)
        session.start()
        // 不再自动开播：模拟模式由 HUDOverlay 的"玩法引导 + 倒计时"启动；
        // AR 模式由校准完成回调启动。
        session.pauseChartClock()
        stage = .practicing
    }

    private func backToWelcome() {
        session.pauseChartClock()
        session.stop()
        stage = .welcome
    }
}
