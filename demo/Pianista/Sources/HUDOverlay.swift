import SwiftUI

/// 叠加在练习画面之上的 HUD：校准引导 + 连击 + 评级 + 状态。
/// 全部采用糖果贴纸风（奶油卡片 + 粗墨边 + 硬投影 + Q 弹）。
struct HUDOverlay: View {
    @ObservedObject var session: PracticeSession
    @ObservedObject var calibration: CalibrationState
    @ObservedObject var songStore: SongStore
    @ObservedObject var fingerTracker: FingerTracker
    @Binding var mode: AppMode
    let onCalibrateTap: () -> Void
    let onBackHome: () -> Void

    @State private var showKeepStillToast = false
    @State private var showSongPicker = false
    @State private var showHowToPlay = true
    @State private var countdown: Int = 0

    private var isReady: Bool {
        isSim || calibration.phase == .ready
    }

    /// 任意模拟模式（平面 / AR 模拟）——不需要走 ARKit 校准流程。
    private var isSim: Bool {
        mode == .flatSim || mode == .arSim
    }

    /// 真机 AR 模式——需要平面检测 + VLM 校准。
    private var isARReal: Bool { mode == .arReal }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                topBar
                Spacer()
                judgementFlash
                Spacer()
                footerBar
                    .padding(.bottom, isSim ? 220 : 0)
            }
            .padding()

            if isARReal {
                FingerTipsOverlay(fingerTracker: fingerTracker)
                    .allowsHitTesting(false)
                calibrationOverlay
                keepStillToast
            }
            if showHowToPlay && isSim && !session.isFinished {
                howToPlayCard
            }
            if countdown > 0 {
                countdownOverlay
            }
            if session.isFinished {
                resultCard
            }
        }
        .onChange(of: calibration.phase) { _, newPhase in
            if newPhase == .ready && isARReal {
                showKeepStillToast = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                    withAnimation { showKeepStillToast = false }
                }
            }
        }
    }

    // MARK: - 首玩引导（仅模拟模式）

    private var howToPlayCard: some View {
        VStack {
            Spacer().frame(height: 80)
            VStack(spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "lightbulb.fill")
                        .font(.system(size: 18, weight: .black))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Candy.lemon))
                        .overlay(Circle().stroke(Candy.ink, lineWidth: 2.5))
                    Text("怎么玩")
                        .font(.candy(18, .black))
                        .foregroundStyle(Candy.ink)
                }
                VStack(alignment: .leading, spacing: 10) {
                    howToRow(num: "1", text: "糖果块从上往下掉，对准下面的琴键", tint: Candy.peach)
                    howToRow(num: "2", text: "糖果碰到判定线时按下对应琴键", tint: Candy.sky)
                    howToRow(num: "3", text: "看不准？跟着手指提示按就行", tint: Candy.mint)
                }
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) {
                        showHowToPlay = false
                    }
                    startCountdown()
                } label: {
                    Text("我知道啦，开始！")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                }
                .buttonStyle(.candy(Candy.mint))
                .padding(.top, 4)
            }
            .padding(22)
            .frame(maxWidth: 380)
            .candyCard(fill: Candy.cream)
            Spacer()
        }
        .transition(.opacity.combined(with: .scale(scale: 0.92)))
        .onAppear {
            session.pauseChartClock()
        }
    }

    private func howToRow(num: String, text: String, tint: Color) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(num)
                .font(.candy(14, .black))
                .frame(width: 26, height: 26)
                .background(Circle().fill(tint))
                .overlay(Circle().stroke(Candy.ink, lineWidth: 2))
                .foregroundStyle(.white)
            Text(text)
                .font(.candy(14, .medium))
                .foregroundStyle(Candy.ink.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 3 秒倒计时

    private var countdownOverlay: some View {
        ZStack {
            Color.black.opacity(0.25).ignoresSafeArea()
            VStack(spacing: 10) {
                Text("准备好啦")
                    .font(.candy(20, .black))
                    .foregroundStyle(.white)
                Text("\(countdown)")
                    .font(.system(size: 110, weight: .black, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 150, height: 150)
                    .background(Circle().fill(Candy.peach))
                    .overlay(Circle().stroke(Candy.ink, lineWidth: 5))
                    .stickerShadow(offset: 7)
                    .contentTransition(.numericText())
                    .animation(.spring(response: 0.3, dampingFraction: 0.5), value: countdown)
            }
        }
        .transition(.opacity)
        .allowsHitTesting(false)
    }

    private func startCountdown() {
        countdown = 3
        tickCountdown()
    }

    private func tickCountdown() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            if countdown > 1 {
                countdown -= 1
                tickCountdown()
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    countdown = 0
                }
                session.resetProgress()
                session.startChartClock()
            }
        }
    }

    // MARK: - "校准完成 / 别挪琴"短提示

    @ViewBuilder
    private var keepStillToast: some View {
        if showKeepStillToast {
            VStack {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20, weight: .black))
                        .foregroundStyle(Candy.leaf)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("琴键对齐好啦")
                            .font(.candy(14, .black))
                            .foregroundStyle(Candy.ink)
                        Text("练习时别移动电子琴，iPad 可以自由动")
                            .font(.candy(12, .medium))
                            .foregroundStyle(Candy.ink.opacity(0.7))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .candyCard(fill: Candy.cream, radius: 16)
                .padding(.top, 70)
                Spacer()
            }
            .transition(.move(edge: .top).combined(with: .opacity))
            .animation(.easeOut(duration: 0.25), value: showKeepStillToast)
        }
    }

    // MARK: - 校准引导覆盖层（占满全屏）

    @ViewBuilder
    private var calibrationOverlay: some View {
        switch calibration.phase {
        case .searchingPlane:
            CenterHint(
                title: "把摄像头对准电子琴",
                subtitle: "慢慢平移 iPad，让 AR 找到琴所在的平面",
                showSpinner: true
            )
        case .planeReady:
            VStack {
                Spacer()
                Button(action: onCalibrateTap) {
                    Label("AI 识别琴键", systemImage: "wand.and.stars")
                        .padding(.horizontal, 24)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.candy(Candy.grape, radius: Candy.radius))
                .padding(.bottom, 80)
            }
        case .capturing:
            ZStack {
                Color.black.opacity(0.4).ignoresSafeArea()
                VStack(spacing: 16) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .scaleEffect(1.6)
                        .tint(Candy.ink)
                    Text("正在用 AI 识别琴键…")
                        .font(.candy(16, .black))
                        .foregroundStyle(Candy.ink)
                    Text("保持 iPad 稳定，约 1–2 秒")
                        .font(.candy(13, .medium))
                        .foregroundStyle(Candy.ink.opacity(0.6))
                }
                .padding(26)
                .candyCard(fill: Candy.cream)
            }
            .transition(.opacity)
        case .failed(let reason):
            VStack {
                Spacer()
                VStack(spacing: 12) {
                    Text("没认出来 😖")
                        .font(.candy(18, .black))
                        .foregroundStyle(Candy.ink)
                    Text(reason)
                        .font(.candy(13, .medium))
                        .foregroundStyle(Candy.ink.opacity(0.7))
                        .multilineTextAlignment(.center)
                    Button(action: onCalibrateTap) {
                        Text("再试一次")
                            .padding(.horizontal, 22)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.candy(Candy.peach))
                }
                .padding(22)
                .candyCard(fill: Candy.cream)
                .padding(.bottom, 80)
                .padding(.horizontal, 40)
            }
        case .ready:
            EmptyView()
        }
    }

    // MARK: - 曲终结果卡

    private var resultCard: some View {
        ZStack {
            Color.black.opacity(0.4).ignoresSafeArea()
            VStack(spacing: 16) {
                Text("完成啦 🎉")
                    .font(.candy(24, .black))
                    .foregroundStyle(Candy.ink)
                Text(session.currentSong.title)
                    .font(.candy(14, .bold))
                    .foregroundStyle(Candy.ink.opacity(0.6))

                let g = grade(forScore: session.score, total: session.notes.count)
                Text(g)
                    .font(.system(size: 72, weight: .black, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 130, height: 130)
                    .background(Circle().fill(gradeColor(g)))
                    .overlay(Circle().stroke(Candy.ink, lineWidth: 5))
                    .stickerShadow(offset: 7)

                HStack(spacing: 14) {
                    statColumn(title: "Perfect", value: "\(session.perfectCount)", color: Candy.mint)
                    statColumn(title: "Good", value: "\(session.goodCount)", color: Candy.lemon)
                    statColumn(title: "Miss", value: "\(session.missCount)", color: Candy.peach)
                    statColumn(title: "连击", value: "×\(session.maxCombo)", color: Candy.sky)
                }

                Text("SCORE  \(String(format: "%06d", session.score))")
                    .font(.system(size: 18, weight: .black, design: .rounded))
                    .foregroundStyle(Candy.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Candy.creamDeep))
                    .overlay(Capsule().stroke(Candy.ink, lineWidth: 2))

                HStack(spacing: 12) {
                    Button {
                        session.resetProgress()
                        session.startChartClock()
                    } label: {
                        Label("再来一次", systemImage: "arrow.counterclockwise")
                            .padding(.horizontal, 18)
                            .padding(.vertical, 11)
                    }
                    .buttonStyle(.candy(Candy.mint))
                    Button {
                        onBackHome()
                    } label: {
                        Label("回主页换曲", systemImage: "house.fill")
                            .padding(.horizontal, 18)
                            .padding(.vertical, 11)
                    }
                    .buttonStyle(.candy(Candy.grape))
                }
                .padding(.top, 4)
            }
            .padding(28)
            .candyCard(fill: Candy.cream)
            .padding(.horizontal, 60)
            .transition(.scale.combined(with: .opacity))
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: session.isFinished)
    }

    private func statColumn(title: String, value: String, color: Color) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.candy(22, .black))
                .foregroundStyle(.white)
                .frame(minWidth: 46)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(color))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Candy.ink, lineWidth: 2))
            Text(title)
                .font(.candy(11, .bold))
                .foregroundStyle(Candy.ink.opacity(0.65))
        }
    }

    private func grade(forScore score: Int, total: Int) -> String {
        guard total > 0 else { return "—" }
        let theoretical = Double(total) * 380
        let ratio = Double(score) / max(theoretical, 1)
        switch ratio {
        case 0.95...: return "S"
        case 0.85..<0.95: return "A"
        case 0.70..<0.85: return "B"
        case 0.50..<0.70: return "C"
        default: return "D"
        }
    }

    private func gradeColor(_ g: String) -> Color {
        switch g {
        case "S": return Candy.bubblegum
        case "A": return Candy.mint
        case "B": return Candy.sky
        case "C": return Candy.lemon
        default:  return Candy.peach
        }
    }

    // MARK: - 顶部：阶段 / 节奏 / 连击 / 得分

    private var topBar: some View {
        HStack(spacing: 10) {
            homeButton
            Button {
                showSongPicker = true
            } label: {
                songBadge
            }
            .buttonStyle(.plain)
            modeToggleButton
            transportButton
            if isReady {
                CandyBadge(title: "TEMPO",
                           value: "♩\(Int(session.bpm)) · \(session.timeSignature.numerator)/\(session.timeSignature.denominator)",
                           tint: Candy.cream)
                BeatIndicator(session: session)
            }
            Spacer()
            if isReady {
                CandyBadge(title: "COMBO", value: "×\(session.combo)",
                           tint: Candy.sky.opacity(0.25), valueColor: Candy.ink)
                CandyBadge(title: "SCORE", value: String(format: "%06d", session.score),
                           tint: Candy.lemon.opacity(0.3), valueColor: Candy.ink)
                if mode == .arReal {
                    recalibrateButton
                }
            }
        }
        .sheet(isPresented: $showSongPicker) {
            SongPickerSheet(session: session, songStore: songStore)
                .presentationDetents([.medium, .large])
        }
    }

    /// 播放 / 暂停 / 停止 三态按钮组
    private var transportButton: some View {
        HStack(spacing: 8) {
            Button {
                if session.isPlaying {
                    session.pauseChartClock()
                } else {
                    session.startChartClock()
                }
            } label: {
                Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .black))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(session.isPlaying ? Candy.lemon : Candy.leaf))
                    .overlay(Circle().stroke(Candy.ink, lineWidth: 2.5))
                    .foregroundStyle(.white)
            }
            .disabled(mode == .arReal && calibration.phase != .ready)
            .opacity(mode == .arReal && calibration.phase != .ready ? 0.4 : 1)

            Button {
                session.resetProgress()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 13, weight: .black))
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Candy.peach))
                    .overlay(Circle().stroke(Candy.ink, lineWidth: 2.5))
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .candyCard(fill: .white, radius: 22, shadow: false)
    }

    private var homeButton: some View {
        Button(action: onBackHome) {
            HStack(spacing: 6) {
                Image(systemName: "house.fill")
                    .font(.system(size: 13, weight: .black))
                Text("主页")
                    .font(.candy(13, .bold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .buttonStyle(.candy(Candy.peach, radius: 18))
    }

    private var modeToggleButton: some View {
        Menu {
            modeMenuItem(.flatSim, label: "平面模拟", icon: "rectangle.on.rectangle")
            modeMenuItem(.arSim,   label: "AR 模拟",  icon: "cube.transparent")
            modeMenuItem(.arReal,  label: "AR 实景",  icon: "arkit")
        } label: {
            HStack(spacing: 6) {
                Image(systemName: modeIcon(mode))
                    .font(.system(size: 12, weight: .black))
                Text(modeShortName(mode))
                    .font(.candy(13, .bold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .black))
                    .opacity(0.7)
            }
            .foregroundStyle(Candy.ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .candyCard(fill: .white, radius: 18, shadow: false)
        }
    }

    @ViewBuilder
    private func modeMenuItem(_ value: AppMode, label: String, icon: String) -> some View {
        Button {
            mode = value
        } label: {
            Label(label, systemImage: icon)
            if mode == value {
                Image(systemName: "checkmark")
            }
        }
    }

    private func modeIcon(_ m: AppMode) -> String {
        switch m {
        case .flatSim: return "rectangle.on.rectangle"
        case .arSim:   return "cube.transparent"
        case .arReal:  return "arkit"
        }
    }

    private func modeShortName(_ m: AppMode) -> String {
        switch m {
        case .flatSim: return "平面"
        case .arSim:   return "AR 模拟"
        case .arReal:  return "AR 实景"
        }
    }

    private var songBadge: some View {
        HStack(spacing: 8) {
            Text(session.currentSong.difficulty.color)
                .font(.system(size: 18))
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text("STAGE")
                        .font(.system(size: 9, weight: .heavy, design: .rounded))
                        .foregroundStyle(Candy.ink.opacity(0.5))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .black))
                        .foregroundStyle(Candy.ink.opacity(0.5))
                }
                Text(session.currentSong.title)
                    .font(.candy(15, .black))
                    .foregroundStyle(Candy.ink)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .candyCard(fill: .white, radius: 14, shadow: false)
    }

    private var recalibrateButton: some View {
        Button {
            calibration.requestRecalibration()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .black))
                Text("重新对齐")
                    .font(.candy(13, .bold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
        .buttonStyle(.candy(Candy.grape, radius: 18))
    }

    // MARK: - 中央：判定弹幕

    private var judgementFlash: some View {
        VStack(spacing: 6) {
            if isReady,
               let judgement = session.lastJudgement,
               session.elapsed - session.lastJudgedAt < 0.6 {
                Text(judgementText(judgement))
                    .font(.system(size: 58, weight: .black, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Candy.judgement(judgement)))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Candy.ink, lineWidth: 4))
                    .stickerShadow(offset: 6)
                    .rotationEffect(.degrees(-4))
                    .transition(.scale.combined(with: .opacity))
            }
            if isReady,
               session.notes.contains(where: {
                   $0.holdResult == .tooShort &&
                   $0.releasedAt.map { session.elapsed - $0 < 0.8 } ?? false
               }) {
                Text("松手太早啦")
                    .font(.candy(20, .black))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Candy.lemon))
                    .overlay(Capsule().stroke(Candy.ink, lineWidth: 2.5))
                    .transition(.opacity)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.5), value: session.lastJudgedAt)
    }

    private func judgementText(_ j: Judgement) -> String {
        switch j {
        case .perfect: return "PERFECT"
        case .good:    return "GOOD"
        case .miss:    return "MISS"
        }
    }

    // MARK: - 底部：状态栏

    private var tempoControls: some View {
        HStack(spacing: 12) {
            Image(systemName: "metronome.fill")
                .font(.system(size: 14, weight: .black))
                .foregroundStyle(session.metronomeEnabled ? Candy.ink : Candy.ink.opacity(0.3))
                .onTapGesture { session.metronomeEnabled.toggle() }
            Text("BPM \(Int(session.bpm))")
                .font(.candy(13, .bold))
                .foregroundStyle(Candy.ink)
                .frame(width: 78, alignment: .leading)
            Slider(value: Binding(
                get: { session.bpm },
                set: { session.bpm = $0 }
            ), in: 40...180, step: 1)
            .tint(Candy.peach)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .candyCard(fill: .white, radius: 16, shadow: false)
    }

    /// 等待模式 + 速度切换 + 指法提示：教学场景"按对再走" + 三档慢速 0.5/0.75/1× + 1-5 指法编号。
    /// 三个都是 PracticeSession 的 @Published 属性——直接绑定，逻辑由 tick() / ARPianoView 消费。
    private var practiceControls: some View {
        HStack(spacing: 8) {
            // 模式切换：自由流 ↔ 等待输入
            Button {
                session.playMode = (session.playMode == .freeFlow) ? .waitForInput : .freeFlow
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: session.playMode == .waitForInput
                          ? "hand.tap.fill" : "music.note.list")
                        .font(.system(size: 12, weight: .black))
                    Text(session.playMode == .waitForInput ? "等候" : "自由")
                        .font(.candy(12, .black))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(session.playMode == .waitForInput
                                           ? Candy.grape : Candy.sky))
                .overlay(Capsule().stroke(Candy.ink, lineWidth: 2))
            }
            .buttonStyle(.plain)

            // 速度三档
            HStack(spacing: 3) {
                speedChip(0.5)
                speedChip(0.75)
                speedChip(1.0)
            }
            .padding(3)
            .background(Capsule().fill(Candy.creamDeep))
            .overlay(Capsule().stroke(Candy.ink, lineWidth: 2))

            // 指法 1-5：超过 5 个 lane 时 canShowFingering=false，按钮置灰禁用
            Button {
                if session.canShowFingering {
                    session.fingeringEnabled.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "hand.raised.fingers.spread.fill")
                        .font(.system(size: 12, weight: .black))
                    Text("1-5")
                        .font(.system(size: 11, weight: .black, design: .rounded))
                }
                .foregroundStyle(session.fingeringEnabled ? .white : Candy.ink.opacity(0.55))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Capsule().fill(session.fingeringEnabled ? Candy.mint : .white))
                .overlay(Capsule().stroke(Candy.ink, lineWidth: 2))
                .opacity(session.canShowFingering ? 1 : 0.35)
            }
            .buttonStyle(.plain)
            .disabled(!session.canShowFingering)
        }
    }

    private func speedChip(_ value: Double) -> some View {
        let active = abs(session.playbackSpeed - value) < 0.01
        // 0.5 → "½", 0.75 → "¾", 1.0 → "1"
        let label: String = {
            switch value {
            case 0.5:  return "½×"
            case 0.75: return "¾×"
            default:   return "1×"
            }
        }()
        return Button {
            session.playbackSpeed = value
        } label: {
            Text(label)
                .font(.candy(11, .black))
                .foregroundStyle(active ? .white : Candy.ink.opacity(0.6))
                .frame(minWidth: 30)
                .padding(.vertical, 3)
                .background(Capsule().fill(active ? Candy.peach : .clear))
        }
        .buttonStyle(.plain)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if isReady {
                CandyBadge(title: "P / G / M",
                           value: "\(session.perfectCount) / \(session.goodCount) / \(session.missCount)",
                           tint: Candy.cream)
                tempoControls
                practiceControls
            }
            Spacer()
            if mode == .arReal {
                if session.midiConnected {
                    CandyBadge(title: "MIDI", value: "已连接", tint: Candy.leaf.opacity(0.3), valueColor: Candy.ink)
                } else {
                    CandyBadge(title: "INPUT",
                               value: "摄像头识别 · \(visibleFingerCount) 指",
                               tint: Candy.cream)
                }
            } else {
                CandyBadge(title: "MODE",
                           value: mode == .arSim ? "AR 模拟（无需真琴）" : "平面模拟",
                           tint: Candy.cream)
            }
        }
    }

    private var visibleFingerCount: Int {
        fingerTracker.fingerObservations.compactMap { $0 }.count
    }
}

// MARK: - 真机模式：把 FingerTracker 输出的 10 指叠加到画面上

/// 画一组指尖小圆点；按下时变绿并标注命中的 MIDI 名称。
/// 真接了 MIDI 硬件时整层隐藏（避免视觉干扰）。
struct FingerTipsOverlay: View {
    @ObservedObject var fingerTracker: FingerTracker

    var body: some View {
        GeometryReader { _ in
            ZStack {
                ForEach(Array(fingerTracker.fingerObservations.enumerated()), id: \.offset) { _, obs in
                    if let obs {
                        FingerTipDot(observation: obs)
                    }
                }
            }
        }
        .ignoresSafeArea()
    }
}

private struct FingerTipDot: View {
    let observation: FingerObservation

    private var color: Color {
        guard observation.midi != nil else { return Candy.ink.opacity(0.4) }
        return observation.local.height < 0.015 ? Candy.leaf : Candy.sky
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(color, lineWidth: 3)
                .frame(width: 24, height: 24)
            Circle()
                .fill(color.opacity(0.4))
                .frame(width: 12, height: 12)
            if let midi = observation.midi {
                Text(midiName(midi))
                    .font(.candy(10, .black))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(color))
                    .overlay(Capsule().stroke(Candy.ink, lineWidth: 1.5))
                    .offset(y: 20)
            }
        }
        .position(observation.screenPoint)
    }

    private func midiName(_ midi: UInt8) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let octave = Int(midi) / 12 - 1
        return "\(names[Int(midi) % 12])\(octave)"
    }
}

// MARK: - 中央居中提示

private struct CenterHint: View {
    let title: String
    let subtitle: String
    let showSpinner: Bool

    var body: some View {
        VStack(spacing: 14) {
            if showSpinner {
                ProgressView()
                    .progressViewStyle(.circular)
                    .scaleEffect(1.4)
                    .tint(Candy.ink)
            }
            Text(title)
                .font(.candy(18, .black))
                .foregroundStyle(Candy.ink)
            Text(subtitle)
                .font(.candy(13, .medium))
                .foregroundStyle(Candy.ink.opacity(0.7))
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .candyCard(fill: Candy.cream)
        .padding(.horizontal, 40)
    }
}

// MARK: - 拍号指示器：n 个糖豆，当前拍点亮，强拍稍大

private struct BeatIndicator: View {
    @ObservedObject var session: PracticeSession

    var body: some View {
        let total = session.timeSignature.numerator
        let activeIndex = Int(floor(session.beatInMeasure))
        HStack(spacing: 6) {
            ForEach(0..<total, id: \.self) { i in
                Circle()
                    .fill(color(for: i, active: activeIndex))
                    .frame(width: i == 0 ? 13 : 10, height: i == 0 ? 13 : 10)
                    .overlay(Circle().stroke(Candy.ink, lineWidth: 1.5))
                    .animation(.spring(response: 0.2, dampingFraction: 0.5), value: activeIndex)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .candyCard(fill: .white, radius: 14, shadow: false)
    }

    private func color(for index: Int, active: Int) -> Color {
        if index == active {
            return index == 0 ? Candy.peach : Candy.mint
        }
        return Candy.ink.opacity(0.18)
    }
}

// MARK: - 选歌弹层

struct SongPickerSheet: View {
    @ObservedObject var session: PracticeSession
    @ObservedObject var songStore: SongStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Difficulty.allCases) { difficulty in
                        let songs = songStore.songs.filter { $0.difficulty == difficulty }
                        if !songs.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 6) {
                                    Text(difficulty.color)
                                    Text(difficulty.rawValue)
                                        .font(.candy(14, .black))
                                        .foregroundStyle(.white)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Candy.difficulty(difficulty)))
                                .overlay(Capsule().stroke(Candy.ink, lineWidth: 2))

                                ForEach(songs) { song in
                                    Button {
                                        session.selectSong(song)
                                        dismiss()
                                    } label: {
                                        row(for: song)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }
            .background(CandyBackground())
            .navigationTitle("选择曲目")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func row(for song: Song) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(song.title)
                    .font(.candy(17, .black))
                    .foregroundStyle(Candy.ink)
                Text(song.subtitle)
                    .font(.candy(12, .medium))
                    .foregroundStyle(Candy.ink.opacity(0.55))
                Text("♩ = \(Int(song.bpm))  ·  \(song.timeSignature.numerator)/\(song.timeSignature.denominator)  ·  \(song.pattern.count) 个音")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(Candy.ink.opacity(0.45))
            }
            Spacer()
            if song.id == session.currentSong.id {
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .black))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Candy.leaf))
                    .overlay(Circle().stroke(Candy.ink, lineWidth: 2))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .candyCard(fill: song.id == session.currentSong.id ? Candy.mint.opacity(0.18) : .white,
                   radius: Candy.radiusSmall, shadow: false)
    }
}
