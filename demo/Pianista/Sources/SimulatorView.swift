import SwiftUI

/// 音游风格的 2D 模拟场景：真实钢琴布局 + 色块从上到下流到对应琴键。
/// 通过 `backdrop` 切换两种"长相"：
///   - .flat：纯 2D 深色渐变背景，最快、最清晰（平面模拟模式）
///   - .ar3D：RealityKit 渲染的 3D 房间，营造"摄像头拍真琴"的氛围（AR 模拟模式）
struct SimulatorView: View {
    enum Backdrop {
        case flat
        case ar3D
    }

    @ObservedObject var session: PracticeSession
    let backdrop: Backdrop
    /// AR 模拟下用：3D 钢琴 → 屏幕投影坐标。.flat 下传一个共享占位即可。
    @ObservedObject var alignment: ARSimAlignment
    /// AR 模拟下"用 VLM 校准 3D 钢琴"用——可为 nil（.flat 下不会触发）。
    let calibrator: VisionCalibrator?

    init(session: PracticeSession,
         backdrop: Backdrop,
         alignment: ARSimAlignment,
         calibrator: VisionCalibrator? = nil) {
        self.session = session
        self.backdrop = backdrop
        self.alignment = alignment
        self.calibrator = calibrator
    }

    var body: some View {
        GeometryReader { geo in
            switch backdrop {
            case .flat:
                flatBody(geo: geo)
            case .ar3D:
                ar3DBody(geo: geo)
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - 平面模拟 body

    @ViewBuilder
    private func flatBody(geo: GeometryProxy) -> some View {
        let kbH = keyboardHeight(for: geo.size)
        let topCapH: CGFloat = 26
        let brandH: CGFloat = 14
        let pianoTotalH = kbH + topCapH + brandH
        let fallH = max(0, geo.size.height - pianoTotalH)
        let layout = PianoLayout(lanes: session.lanes,
                                 totalWidth: geo.size.width,
                                 keyboardHeight: kbH)

        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(red: 0.93, green: 0.91, blue: 1.00),
                                    Candy.cream],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            LinearGradient(colors: [Candy.grape.opacity(0.18),
                                    Candy.sky.opacity(0.06)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: fallH)
                .frame(maxWidth: .infinity, alignment: .top)
                .allowsHitTesting(false)

            FallingArea(session: session,
                        layout: layout,
                        fallHeight: fallH)
                .frame(height: fallH)
                .frame(maxWidth: .infinity, alignment: .top)

            VStack(spacing: 0) {
                Spacer()
                PianoBody(layout: layout,
                          session: session,
                          keyboardHeight: kbH,
                          topCapHeight: topCapH,
                          brandHeight: brandH)
                    .frame(height: pianoTotalH)
            }
            .ignoresSafeArea(edges: .bottom)
        }
    }

    // MARK: - AR 模拟 body：所有 2D 叠加按 3D 钢琴投影坐标对齐

    @ViewBuilder
    private func ar3DBody(geo: GeometryProxy) -> some View {
        // 叠加层的尺寸权威来自 ARView.bounds（通过 alignment.viewSize 发布），
        // 而不是父 GeometryReader 的 geo.size——两者通常一致，
        // 但首次 layout / 旋转 / sheet 切换的瞬态帧里 ARView 可能还没完成 layout，
        // 此时拿 geo.size 会导致叠加层与 screenCenters（来自 ARView.bounds）短暂错位。
        // alignment.viewSize 尚未上报（== .zero）时退回 geo.size 作 fallback，
        // 避免叠加层第 1 帧不可见。
        let overlaySize: CGSize = alignment.viewSize.width > 1
            ? alignment.viewSize
            : geo.size
        ZStack {
            // 3D 钢琴本体（"真实物体"）
            Sim3DBackgroundView(alignment: alignment, session: session)

            // 下落色块 + 判定线 —— 按 projection.screenCenters 对齐每个琴键
            ARFallingArea(session: session,
                          alignment: alignment,
                          projection: alignment.projection,
                          viewSize: overlaySize)
                .allowsHitTesting(false)

            // 透明 hit area + 贴键光斑（即将命中/按下中）
            ARKeyOverlay(session: session,
                         alignment: alignment,
                         projection: alignment.projection,
                         viewSize: overlaySize)

            // VLM 校准识别框（按下"VLM 校准"按钮后显示一段时间）
            if let corners = alignment.vlmCornersScreen {
                VLMCornersOverlay(corners: corners)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            // AR 取景装饰（四角识别框、扫描线、CAM 01 标签 + 状态文字）。
            // **整层不可命中**——避免顶部状态条/按钮区拦截下方 ARKeyOverlay 的 DragGesture。
            // VLM 校准按钮单独抽到下面那层，按钮自身可点。
            ARSimChrome(alignment: alignment)
                .allowsHitTesting(false)

            // VLM 校准按钮——独立层，只有按钮本身命中，其余区域穿透到 ARKeyOverlay。
            if calibrator != nil {
                VLMCalibrateButtonLayer(alignment: alignment, calibrator: calibrator)
            }

            // VLM 全屏加载层（按下校准按钮后显示，盖住整个屏幕，给用户明确的"等一下"反馈）
            if alignment.vlmRunning {
                VLMLoadingOverlay(status: alignment.vlmStatus)
                    .transition(.opacity)
            }
        }
    }

    private func keyboardHeight(for size: CGSize) -> CGFloat {
        min(220, max(160, size.height * 0.32))
    }
}

// MARK: - AR 模拟模式专属的 HUD 装饰

/// 模拟"摄像头实时取景"的视觉氛围：
///   - 四角的 AR 取景框
///   - 顶部"AR · 模拟视图"小标签 + 闪烁红点
/// 让用户一眼区分"AR 模拟"和"平面模拟"。
private struct ARSimChrome: View {
    @ObservedObject var alignment: ARSimAlignment
    @State private var blink = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 四角 L 形识别框
                cornerBracket(at: .topLeading,    in: geo.size)
                cornerBracket(at: .topTrailing,   in: geo.size)
                cornerBracket(at: .bottomLeading, in: geo.size)
                cornerBracket(at: .bottomTrailing, in: geo.size)

                // 顶部居中的"AR · 模拟视图"小标签 + 状态文字。
                // VLM 按钮已抽到 VLMCalibrateButtonLayer，让本层整层可 allowsHitTesting(false)
                // 而不会丢失按钮交互。
                VStack {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Candy.peach)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(Candy.ink, lineWidth: 1.5))
                            .opacity(blink ? 0.4 : 1)
                            .onAppear {
                                withAnimation(.easeInOut(duration: 0.7).repeatForever()) {
                                    blink.toggle()
                                }
                            }
                        Text("AR · 模拟视图")
                            .font(.candy(12, .black))
                            .foregroundStyle(Candy.ink)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .candyCard(fill: Candy.cream, radius: 14)
                    .padding(.top, 14)
                    Spacer()
                    if let status = alignment.vlmStatus {
                        Text(status)
                            .font(.candy(12, .bold))
                            .foregroundStyle(Candy.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .candyCard(fill: Candy.lemon, radius: 12)
                            .padding(.bottom, 230)
                    }
                }
            }
        }
    }

    private func cornerBracket(at alignment: Alignment, in size: CGSize) -> some View {
        let armLen: CGFloat = 26
        let thick: CGFloat = 4
        let color = Candy.grape
        let isTop = alignment == .topLeading || alignment == .topTrailing
        let isLeading = alignment == .topLeading || alignment == .bottomLeading
        return ZStack {
            Capsule()
                .fill(color)
                .frame(width: armLen, height: thick)
                .offset(x: isLeading ? armLen / 2 : -armLen / 2,
                        y: isTop ? thick / 2 : -thick / 2)
            Capsule()
                .fill(color)
                .frame(width: thick, height: armLen)
                .offset(x: isLeading ? thick / 2 : -thick / 2,
                        y: isTop ? armLen / 2 : -armLen / 2)
        }
        .frame(width: size.width, height: size.height, alignment: alignment)
        .padding(20)
        .allowsHitTesting(false)
    }
}

// MARK: - VLM 校准按钮独立层
//
// 为什么单拆一层：原先 VLM 按钮位于 `ARSimChrome` 内，而 `ARSimChrome` 为了画
// 顶部状态条 / 扫描线 / 四角识别框，自身就是个全屏 ZStack。SwiftUI 中越靠后的
// 兄弟视图位于命中层越上方——这意味着 ARSimChrome 整层覆盖在 `ARKeyOverlay`
// 之上，会拦截除按钮以外的所有触摸（即便那些位置只是透明的装饰）。
//
// 修复：`ARSimChrome` 整层 `.allowsHitTesting(false)`（在上一步已加），按钮抽
// 出来单独成一层。这层的 GeometryReader 里只有 Button 本身具有命中区域，其余
// 空白区域穿透到下层 `ARKeyOverlay` 的 DragGesture——顶部琴键终于可点。
private struct VLMCalibrateButtonLayer: View {
    @ObservedObject var alignment: ARSimAlignment
    let calibrator: VisionCalibrator?

    var body: some View {
        GeometryReader { _ in
            VStack {
                HStack {
                    Spacer()
                    button
                    Spacer()
                }
                .padding(.top, 14)
                Spacer()
            }
        }
        // 整层不设 contentShape——VStack/HStack/Spacer 默认不可命中，
        // 命中只发生在 Button 本身。其余位置穿透到 ARKeyOverlay。
    }

    @ViewBuilder
    private var button: some View {
        Button(action: runVLMCalibration) {
            HStack(spacing: 6) {
                if alignment.vlmRunning {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .scaleEffect(0.7)
                } else {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 13, weight: .black))
                        .foregroundStyle(.white)
                }
                Text(alignment.vlmRunning ? "校准中…" : "AI 识别琴键")
                    .padding(.vertical, 2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .buttonStyle(.candy(Candy.grape, radius: 16))
        .disabled(alignment.vlmRunning || calibrator == nil)
        .opacity((alignment.vlmRunning || calibrator == nil) ? 0.65 : 1)
    }

    // MARK: - VLM 校准流程

    /// 用 ARView 当前画面跑一次 VLM 校准。
    /// - 触发瞬间立刻把 `vlmRunning` 置 true，让上层加载层覆盖整个屏幕
    /// - 通过 `vlmStatus` 把"截图 / 上传 / 模型分析"三段进度发布给 UI
    /// - 成功后把 VLM 返回的 4 个角点画到屏幕上 5s
    private func runVLMCalibration() {
        guard let calibrator = calibrator else { return }
        guard let captureSnapshot = alignment.captureSnapshot else {
            alignment.vlmStatus = "ARView 未就绪"
            return
        }
        alignment.vlmRunning = true
        alignment.vlmStatus = "正在截图…"
        alignment.vlmCornersScreen = nil
        captureSnapshot { image in
            guard let image = image else {
                alignment.vlmStatus = "截图失败"
                alignment.vlmRunning = false
                return
            }
            alignment.vlmStatus = "上传到 VLM…"
            Task { @MainActor in
                do {
                    alignment.vlmStatus = "模型分析中…"
                    let obs = try await calibrator.detectKeyboard(in: image)
                    applyVLMResult(obs)
                } catch {
                    alignment.vlmStatus = "失败：\(error.localizedDescription)"
                    alignment.vlmRunning = false
                }
            }
        }
    }

    /// 把 VLM 给的归一化角点映射成屏幕坐标，画 5 秒钟然后自动消失。
    private func applyVLMResult(_ obs: VLMKeyboardObservation) {
        let size = alignment.viewSize
        guard size.width > 1 else {
            alignment.vlmStatus = "屏幕尺寸未知"
            alignment.vlmRunning = false
            return
        }
        let mapped = obs.corners.map { p in
            CGPoint(x: p.x * size.width, y: p.y * size.height)
        }
        alignment.vlmCornersScreen = mapped
        alignment.vlmStatus = "VLM 识别到 \(obs.whiteKeyCount) 个白键"
        alignment.vlmRunning = false
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            // 5s 后再清——但仅在还是这次结果时清，避免覆盖更新的状态
            if alignment.vlmCornersScreen == mapped {
                alignment.vlmCornersScreen = nil
                alignment.vlmStatus = nil
            }
        }
    }
}

// MARK: - VLM 识别结果可视化：把 4 个角点连成多边形 + 标 "VLM detected"

private struct VLMCornersOverlay: View {
    let corners: [CGPoint]

    var body: some View {
        ZStack {
            Path { p in
                guard corners.count == 4 else { return }
                p.move(to: corners[0])
                for c in corners.dropFirst() { p.addLine(to: c) }
                p.closeSubpath()
            }
            .stroke(Candy.grape,
                    style: StrokeStyle(lineWidth: 3.5, dash: [9, 5]))

            ForEach(corners.indices, id: \.self) { i in
                Circle()
                    .fill(Candy.lemon)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().stroke(Candy.ink, lineWidth: 2))
                    .position(corners[i])
            }
        }
    }
}

// MARK: - VLM 校准加载层：盖住整屏，给用户明确的"模型在思考"反馈

/// 按下"AI 识别琴键"按钮后立刻出现：
///   - 半透明蒙层屏蔽误触
///   - 中央糖果卡片：Q 弹的魔法棒 + 旋转糖果光环
///   - 实时状态文字（"正在截图… / 上传… / 模型分析中…"）
/// 比按钮上的小 spinner 醒目得多，避免用户以为 App 卡死了。
private struct VLMLoadingOverlay: View {
    let status: String?
    @State private var ringAngle: Double = 0
    @State private var pulse: Bool = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.3)
                .ignoresSafeArea()

            // 中央卡片
            VStack(spacing: 18) {
                ZStack {
                    // 外层旋转的糖果光环
                    Circle()
                        .trim(from: 0, to: 0.72)
                        .stroke(LinearGradient(colors: [Candy.grape,
                                                        Candy.bubblegum,
                                                        Candy.grape.opacity(0)],
                                               startPoint: .leading,
                                               endPoint: .trailing),
                                style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .frame(width: 76, height: 76)
                        .rotationEffect(.degrees(ringAngle))
                        .onAppear {
                            withAnimation(.linear(duration: 1.2)
                                .repeatForever(autoreverses: false)) {
                                ringAngle = 360
                            }
                        }
                    // 内层 Q 弹的魔法棒
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 28, weight: .black))
                        .foregroundStyle(.white)
                        .frame(width: 54, height: 54)
                        .background(Circle().fill(Candy.grape))
                        .overlay(Circle().stroke(Candy.ink, lineWidth: 2.5))
                        .scaleEffect(pulse ? 1.08 : 0.92)
                        .onAppear {
                            withAnimation(.easeInOut(duration: 0.9)
                                .repeatForever(autoreverses: true)) {
                                pulse.toggle()
                            }
                        }
                }
                .padding(.bottom, 4)

                Text("正在认琴键啦")
                    .font(.candy(17, .black))
                    .foregroundStyle(Candy.ink)
                Text(status ?? "正在分析…")
                    .font(.candy(12, .bold))
                    .foregroundStyle(Candy.ink.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
                    .lineLimit(2)

                // 三段进度提示
                HStack(spacing: 8) {
                    stepDot(label: "截图", state: stepState(.capture))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .black))
                        .foregroundStyle(Candy.ink.opacity(0.3))
                    stepDot(label: "上传", state: stepState(.upload))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .black))
                        .foregroundStyle(Candy.ink.opacity(0.3))
                    stepDot(label: "识别", state: stepState(.infer))
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 22)
            .candyCard(fill: Candy.cream)
        }
        .contentShape(Rectangle())
        // 拦截触摸：校准期间不允许误触琴键
        .onTapGesture { }
    }

    @ViewBuilder
    private func stepDot(label: String, state: StepState) -> some View {
        let color: Color = {
            switch state {
            case .done: return Candy.mint
            case .active: return Candy.lemon
            case .pending: return Candy.ink.opacity(0.18)
            }
        }()
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 9, height: 9)
                .overlay(Circle().stroke(Candy.ink.opacity(state == .pending ? 0.2 : 0.6), lineWidth: 1.5))
            Text(label)
                .font(.candy(11, .bold))
                .foregroundStyle(state == .pending ? Candy.ink.opacity(0.4) : Candy.ink)
        }
    }

    enum StepState { case pending, active, done }
    enum StepID { case capture, upload, infer }

    private func stepState(_ id: StepID) -> StepState {
        let s = status ?? ""
        let phase: StepID = {
            if s.contains("截") { return .capture }
            if s.contains("上传") { return .upload }
            return .infer
        }()
        let order: [StepID] = [.capture, .upload, .infer]
        guard let i = order.firstIndex(of: id),
              let cur = order.firstIndex(of: phase) else { return .pending }
        if i < cur { return .done }
        if i == cur { return .active }
        return .pending
    }
}

// MARK: - 钢琴琴体（顶盖 + 品牌条 + 键盘）

/// 把键盘"嵌"在一个有顶盖+品牌条+底部投影的琴体里，让 2D 键盘视觉上变成"真琴"。
private struct PianoBody: View {
    let layout: PianoLayout
    @ObservedObject var session: PracticeSession
    let keyboardHeight: CGFloat
    let topCapHeight: CGFloat
    let brandHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            // 顶盖：糖果葡萄色琴盖 + 高光条
            ZStack {
                LinearGradient(colors: [
                    Candy.grape,
                    Color(red: 0.55, green: 0.46, blue: 0.86)
                ], startPoint: .top, endPoint: .bottom)
                // 顶面"高光带"
                LinearGradient(colors: [.white.opacity(0.0),
                                        .white.opacity(0.30),
                                        .white.opacity(0.0)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(height: 3)
                    .offset(y: -topCapHeight / 2 + 4)
            }
            .frame(height: topCapHeight)
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 16,
                                              bottomLeadingRadius: 0,
                                              bottomTrailingRadius: 0,
                                              topTrailingRadius: 16))

            // 品牌条：奶油底 + 圆体 "Pianista" 品牌字
            ZStack {
                Candy.creamDeep
                Text("Pianista")
                    .font(.candy(11, .black))
                    .tracking(2)
                    .foregroundStyle(Candy.ink.opacity(0.7))
            }
            .frame(height: brandHeight)

            // 键盘
            PianoKeyboardView(session: session, layout: layout)
                .frame(height: keyboardHeight)
                .background(
                    // 琴键之下露出的琴体底色（让键盘看起来嵌在琴体里）
                    Candy.ink.opacity(0.85)
                )
        }
    }
}

// MARK: - AR 模拟下的"轻量键盘层"：透明 hit area + 命中光斑

/// 在 AR 模拟模式下，琴键本身由 3D 钢琴呈现，不再画 2D 琴体。
/// 这层只负责：
///   - 接收触摸，把屏幕区域映射回 lane（沿用 PianoLayout 的 midiAt）
///   - 在曲目用到的琴键位置上画一圈贴键的发光晕：
///       · upcoming（即将命中）：冷色淡光
///       · pressed（玩家按下中）：暖色实光
///   - 命中后的瞬时闪光由 FallingArea 已有的 activeFlash 负责，这里不重复
private struct ARKeyOverlay: View {
    @ObservedObject var session: PracticeSession
    @ObservedObject var alignment: ARSimAlignment
    /// 高频投影坐标——单独订阅，让"按下/松开"事件不会触发投影刷新链路，反之亦然。
    @ObservedObject var projection: ARSimProjection
    let viewSize: CGSize

    @State private var activeMIDIs: Set<UInt8> = []

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 曲目用到的琴键位置画"贴键光晕"，提示玩家"这里要按"
            ForEach(laneMIDIs(), id: \.self) { midi in
                let pressed = activeMIDIs.contains(midi)
                let upcoming = upcomingIntensity(forMidi: midi)
                if (pressed || upcoming > 0),
                   let center = projection.screenCenters[midi] {
                    keyHalo(at: center,
                            isBlack: Self.isBlack(midi),
                            pressed: pressed,
                            intensity: pressed ? 1.0 : upcoming)
                }
            }
        }
        .frame(width: viewSize.width, height: viewSize.height)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if let midi = midiAt(point: value.location),
                       !activeMIDIs.contains(midi) {
                        for old in activeMIDIs { releaseMIDI(old) }
                        activeMIDIs = [midi]
                        pressMIDI(midi)
                        alignment.pressedMIDIs = activeMIDIs
                    }
                }
                .onEnded { _ in
                    for midi in activeMIDIs { releaseMIDI(midi) }
                    activeMIDIs.removeAll()
                    alignment.pressedMIDIs.removeAll()
                }
        )
    }

    /// 触摸点 → MIDI：找触摸点离哪个琴键的"长度中线"最近。
    /// 琴键在屏幕上是一段沿透视方向的狭长矩形，用线段距离比单点距离精确得多——
    /// 玩家点琴键中部 / 远端 / 近端都应该命中同一个琴键。
    private func midiAt(point: CGPoint) -> UInt8? {
        let candidates = laneMIDIs()
        var bestMidi: UInt8?
        var bestDist: CGFloat = .infinity
        // 黑键比白键又短又靠后（深度 ~62%、y 更高），屏幕投影只占琴面上半段。
        // 玩家本能去点屏幕下方"判定线附近"的黑键 x 位置，那里在黑键 segment 之外，
        // 离原 segment 几十像素，再多 bias 都救不回来。
        //
        // 解决：把黑键 segment 沿透视方向虚拟延长到判定线 y（= 白键近端 y），
        // 让黑键的可命中带和白键一样覆盖整个琴面 y 范围。
        // 玩家点判定线高度的黑键 x 附近，d_black ≈ 0，自然胜过相邻白键。
        let judgementLineY = projection.whiteKeyTopY
        // bias 收紧到 0.65：黑键 x 偏 0.3 个白键宽时仍能胜过 x 居中的白键，
        // 但点白键正中（d_white ≈ 0）时 d_black × 0.65 > 0，不会误抢白键。
        let blackBias: CGFloat = 0.65
        for midi in candidates {
            guard let near = projection.screenCenters[midi] else { continue }
            let far = projection.keyFarPoints[midi] ?? near
            let segNear: CGPoint
            if Self.isBlack(midi), judgementLineY > near.y + 0.5 {
                let dy = near.y - far.y
                if abs(dy) > 0.5 {
                    let t = (judgementLineY - far.y) / dy
                    segNear = CGPoint(x: far.x + (near.x - far.x) * t,
                                      y: judgementLineY)
                } else {
                    segNear = near
                }
            } else {
                segNear = near
            }
            let d = distanceFromPointToSegment(point, segNear, far)
                * (Self.isBlack(midi) ? blackBias : 1.0)
            if d < bestDist {
                bestDist = d
                bestMidi = midi
            }
        }
        // 命中半径 = 白键屏幕宽 × 0.55，跟琴键本身宽度匹配，
        // 避免跨越到邻键。点空白区域不触发任何琴键。
        let limit = projection.whiteKeyScreenWidth * 0.55
        return bestDist <= limit ? bestMidi : nil
    }

    /// 触摸点 p 到线段 (a, b) 的垂直距离
    private func distanceFromPointToSegment(_ p: CGPoint,
                                            _ a: CGPoint,
                                            _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        if len2 < 0.5 {
            return hypot(p.x - a.x, p.y - a.y)
        }
        var t = ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2
        t = max(0, min(1, t))
        let proj = CGPoint(x: a.x + t * dx, y: a.y + t * dy)
        return hypot(p.x - proj.x, p.y - proj.y)
    }

    private func laneMIDIs() -> [UInt8] {
        session.lanes
    }

    private func upcomingIntensity(forMidi midi: UInt8) -> Double {
        guard let laneIndex = session.lanes.firstIndex(of: midi) else { return 0 }
        guard let item = session.visibleNotes()
            .filter({ $0.note.judged == nil
                      && $0.lane == laneIndex
                      && $0.progress > 0.78 })
            .max(by: { $0.progress < $1.progress })
        else { return 0 }
        return min(1.0, (item.progress - 0.78) / 0.22)
    }

    @ViewBuilder
    private func keyHalo(at center: CGPoint,
                         isBlack: Bool,
                         pressed: Bool,
                         intensity: Double) -> some View {
        let color = pressed
            ? Candy.lemon
            : Candy.sky
        let w = projection.whiteKeyScreenWidth * (isBlack ? 0.7 : 0.85)
        let h = w * (isBlack ? 0.7 : 0.5)

        Capsule()
            .fill(color.opacity(0.55 * intensity + (pressed ? 0.25 : 0)))
            .frame(width: w, height: h)
            .blur(radius: pressed ? 4 : 6)
            .blendMode(.screen)
            .overlay {
                Capsule()
                    .stroke(color.opacity(pressed ? 0.95 : 0.6 * intensity),
                            lineWidth: pressed ? 2 : 1)
                    .blur(radius: 0.4)
            }
            .shadow(color: color.opacity(pressed ? 0.9 : 0.5 * intensity),
                    radius: pressed ? 14 : 8)
            .position(center)
    }

    private func pressMIDI(_ midi: UInt8) {
        if let lane = session.lanes.firstIndex(of: midi) {
            session.pressLaneOn(lane)
        } else {
            session.playSoundOnly(midi: midi)
        }
    }

    private func releaseMIDI(_ midi: UInt8) {
        if let lane = session.lanes.firstIndex(of: midi) {
            session.pressLaneOff(lane)
        }
    }

    private static func isBlack(_ midi: UInt8) -> Bool {
        [1, 3, 6, 8, 10].contains(Int(midi) % 12)
    }
}

// MARK: - AR 模拟下的下落色块：完全按琴键投影坐标绘制

/// AR 模拟模式的 3D 玩法（Synthesia AR / Beat Saber 风格）：
/// 色块**不**从屏幕顶往下落，而是从琴键的远端（靠琴体那一侧）沿琴面向前滑到判定线。
/// 运动方向 = 琴键长度方向，距离 = 琴键长度（≈15cm）。
/// 这样：
///   - 色块自带 3D 透视（远小近大），看起来真的"贴在琴面上"
///   - 玩家眼睛只在琴键平面内追踪，不用上下扫整屏
///   - 没有"色块挡住琴键"的视觉冲突——色块就是琴键的一部分
private struct ARFallingArea: View {
    @ObservedObject var session: PracticeSession
    @ObservedObject var alignment: ARSimAlignment
    /// 高频投影坐标——单独订阅，避免 alignment 上的 pressedMIDIs/VLM 等
    /// 低频事件每次触发都顺带重画一整个下落区。
    @ObservedObject var projection: ARSimProjection
    let viewSize: CGSize

    var body: some View {
        let bottomY = max(projection.whiteKeyTopY, viewSize.height * 0.55)

        ZStack(alignment: .topLeading) {
            // 1. 立体光锥：从屏幕顶上方"投射"到琴键面，告诉玩家**该按哪个键**。
            //    只在色块快到达判定线时（progress > 0.7）才点亮，避免提前太久干扰。
            ForEach(session.lanes, id: \.self) { midi in
                if let center = projection.screenCenters[midi] {
                    let isBlack = Self.isBlack(midi)
                    let baseColor = keyColor(for: midi)
                    let intensity = beamIntensity(forMIDI: midi)
                    if intensity > 0.01 {
                        spotlightBeam(centerX: center.x,
                                      topY: 0,
                                      bottomY: bottomY,
                                      isBlack: isBlack,
                                      color: baseColor,
                                      intensity: intensity)
                    }
                }
            }

            // 2. 沿琴面滑入的色块：从远端点滑到前沿点（判定线）。
            //    progress 0 = 贴在琴键远端（靠琴体）、progress 1 = 到达判定线（玩家这一侧）。
            ForEach(session.visibleNotes(), id: \.note.id) { item in
                if let midi = midiFor(lane: item.lane),
                   let nearPoint = projection.screenCenters[midi],
                   let farPoint = projection.keyFarPoints[midi] {
                    keySurfaceTile(item: item,
                                   midi: midi,
                                   near: nearPoint,
                                   far: farPoint)
                }
            }

            // 3. 接近判定线的"落点光晕"
            ForEach(session.visibleNotes(), id: \.note.id) { item in
                if item.note.judged == nil,
                   item.progress > 0.85,
                   let midi = midiFor(lane: item.lane),
                   let center = projection.screenCenters[midi] {
                    let strength = min(1.0, (item.progress - 0.85) / 0.15)
                    landingHalo(at: center,
                                color: keyColor(for: midi),
                                isBlack: Self.isBlack(midi),
                                strength: strength)
                }
            }

            // 4. 命中冲击波
            ForEach(session.visibleNotes(), id: \.note.id) { item in
                if let j = item.note.judged,
                   item.note.holdResult != .tooShort,
                   item.progress >= 1.0 && item.progress < 1.15,
                   let midi = midiFor(lane: item.lane),
                   let center = projection.screenCenters[midi] {
                    let t = min(1.0, (item.progress - 1.0) / 0.15)
                    impactWave(at: center,
                               color: judgementColor(j),
                               progress: t)
                }
            }

            // 5. 判定线（沿白键前沿，跟 3D 钢琴一起轻微摆动）
            if projection.screenCenters.count > 1 {
                Capsule()
                    .fill(Candy.peach)
                    .overlay(Capsule().stroke(Candy.ink, lineWidth: 2))
                    .frame(width: viewSize.width * 0.96, height: 7)
                    .position(x: viewSize.width / 2, y: bottomY)
            }
        }
        .frame(width: viewSize.width, height: viewSize.height)
        .clipped()
    }

    /// 沿琴面滑入的色块：从远端点 `far` 滑到前沿点 `near`。
    /// - 位置 = lerp(far, near, progress)，与琴键长度方向完全一致
    /// - 大小 = 随 progress 线性插值（远端 0.55×、近端 1.0×），自带 3D 透视
    /// - 长音 = lengthRatio 大时拖尾向远端拉长
    @ViewBuilder
    private func keySurfaceTile(item: (note: ChartNote,
                                       progress: Double,
                                       lane: Int,
                                       lengthRatio: Double),
                                midi: UInt8,
                                near: CGPoint,
                                far: CGPoint) -> some View {
        let isBlack = Self.isBlack(midi)
        let baseColor = color(for: item.note,
                              fallback: keyColor(for: midi))

        let p = max(0.0, min(1.2, item.progress))
        // 色块"头部"（最靠近判定线的那一端）的位置
        let headPoint = lerp(far, near, t: CGFloat(p))
        // 色块"尾部"（按时值拉长）—— lengthRatio 0.2 ≈ 八分音符，0.5 ≈ 二分音符
        let tailP = max(0.0, p - Double(item.lengthRatio) * 0.4 - 0.18)
        let tailPoint = lerp(far, near, t: CGFloat(tailP))

        // 色块的"屏幕方向"——沿琴键长度方向，自动倾斜适配透视
        let dx = headPoint.x - tailPoint.x
        let dy = headPoint.y - tailPoint.y
        let len = max(1, hypot(dx, dy))
        let angle = atan2(dy, dx)

        // 色块宽度（横跨琴键短边方向）：根据 progress 插值，远端窄、近端宽
        let headScale = 0.55 + 0.45 * CGFloat(min(1.0, p))
        let tailScale = 0.55 + 0.45 * CGFloat(min(1.0, max(0, tailP)))
        let baseW = projection.whiteKeyScreenWidth * (isBlack ? 0.55 : 0.85)

        // 高亮强度：越接近判定线越亮
        let glow = max(0, min(1, (item.progress - 0.7) / 0.3))

        // 用一个矩形（沿琴键方向）+ 渐变 + 旋转贴到琴面上。
        // 因为长度方向是 (tail → head)，我们让矩形长边 = len，短边 = baseW，
        // 然后旋转 angle 让它对齐琴键方向。
        let midPoint = CGPoint(x: (headPoint.x + tailPoint.x) / 2,
                               y: (headPoint.y + tailPoint.y) / 2)

        // 矩形会按琴键长度方向绘制：x 方向是"沿琴面长度"，y 方向是"横跨琴键短边"。
        // 远端窄 / 近端宽 用 TrapezoidShape 实现——topWidth 对应 tail（远端），bottomWidth 对应 head（近端）。
        TrapezoidShape(topWidth: baseW * tailScale,
                       bottomWidth: baseW * headScale)
            .fill(LinearGradient(colors: [baseColor.opacity(0.0),
                                          baseColor.opacity(0.85),
                                          baseColor],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(
                TrapezoidShape(topWidth: baseW * tailScale,
                               bottomWidth: baseW * headScale)
                    .stroke(Color.white.opacity(0.65), lineWidth: 1.2)
            )
            // 头部发光"封口"——色块的"脚尖"，告诉玩家命中点
            .overlay(alignment: .bottom) {
                Capsule()
                    .fill(LinearGradient(colors: [.white.opacity(0.0),
                                                  .white.opacity(0.95),
                                                  .white.opacity(0.0)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: baseW * headScale * 0.9, height: 3)
                    .blur(radius: 0.5)
                    .padding(.bottom, 1)
            }
            .frame(width: max(baseW * tailScale, baseW * headScale),
                   height: len)
            .shadow(color: baseColor.opacity(0.55 + 0.4 * glow),
                    radius: 8 + 6 * glow)
            // 旋转：让矩形长边对齐 (tail → head) 方向。
            // SwiftUI 默认矩形的"上→下"方向是 y 轴正向，我们要把它转到 angle 这个方向，
            // 所以加 .pi/2（让 "x 正向" 对应 "矩形从 top 到 bottom"）。
            .rotationEffect(.radians(Double(angle) - .pi / 2),
                            anchor: .center)
            .position(midPoint)
    }

    /// 沿屏幕方向做线性插值
    private func lerp(_ a: CGPoint, _ b: CGPoint, t: CGFloat) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * t,
                y: a.y + (b.y - a.y) * t)
    }

    /// 该 lane 当前的"光锥强度"：取最近一个未判定/刚命中音符的 progress
    /// progress 0.6 起淡入（比之前 0.4 晚——避免和琴面色块同时干扰），
    /// 1.0 达到峰值，1.2 后淡出
    private func beamIntensity(forMIDI midi: UInt8) -> Double {
        guard let lane = session.lanes.firstIndex(of: midi) else { return 0 }
        var maxIntensity: Double = 0
        for item in session.visibleNotes() where item.lane == lane {
            let p = item.progress
            let i: Double
            if p < 0.6 {
                i = 0
            } else if p < 1.0 {
                i = (p - 0.6) / 0.4
            } else if p < 1.25 {
                i = 1.0 - (p - 1.0) / 0.25
            } else {
                i = 0
            }
            if i > maxIntensity { maxIntensity = i }
        }
        return maxIntensity
    }

    /// 立体光锥：屏幕顶端为光源（窄）、判定线为落点（宽），模拟从天花板斜射到琴键的聚光灯
    @ViewBuilder
    private func spotlightBeam(centerX: CGFloat,
                               topY: CGFloat,
                               bottomY: CGFloat,
                               isBlack: Bool,
                               color: Color,
                               intensity: Double) -> some View {
        let topW = projection.whiteKeyScreenWidth * (isBlack ? 0.10 : 0.16)
        let botW = projection.whiteKeyScreenWidth * (isBlack ? 0.62 : 0.95)
        let height = bottomY - topY
        let alphaMid = 0.08 * intensity
        let alphaBot = 0.25 * intensity
        ZStack {
            // 主光锥（梯形）
            TrapezoidShape(topWidth: topW, bottomWidth: botW)
                .fill(LinearGradient(colors: [color.opacity(0.0),
                                              color.opacity(alphaMid),
                                              color.opacity(alphaBot)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: max(topW, botW), height: height)
                .blendMode(.screen)
            // 落地光斑（椭圆）
            Ellipse()
                .fill(RadialGradient(colors: [color.opacity(0.55 * intensity),
                                              color.opacity(0.0)],
                                     center: .center,
                                     startRadius: 2,
                                     endRadius: botW * 0.55))
                .frame(width: botW * 1.1, height: 22)
                .blendMode(.screen)
                .offset(y: height / 2 - 8)
        }
        .position(x: centerX, y: topY + height / 2)
    }

    /// 落点光晕：在判定线上方画一个椭圆光环，progress 越接近 1 越亮
    @ViewBuilder
    private func landingHalo(at point: CGPoint,
                             color: Color,
                             isBlack: Bool,
                             strength: Double) -> some View {
        let w = projection.whiteKeyScreenWidth * (isBlack ? 0.85 : 1.05)
        let h = w * 0.42

        ZStack {
            Ellipse()
                .fill(RadialGradient(colors: [color.opacity(0.7 * strength),
                                              color.opacity(0.0)],
                                     center: .center,
                                     startRadius: 0,
                                     endRadius: w * 0.55))
                .frame(width: w * 1.6, height: h * 1.6)
                .blendMode(.screen)
            Ellipse()
                .stroke(color.opacity(0.85 * strength),
                        lineWidth: 1.5 + 1.5 * strength)
                .frame(width: w, height: h)
                .blendMode(.screen)
        }
        .position(point)
    }

    /// 命中冲击波：从琴键面向外快速扩散的环
    @ViewBuilder
    private func impactWave(at point: CGPoint,
                            color: Color,
                            progress: Double) -> some View {
        let size = projection.whiteKeyScreenWidth * (1.2 + 1.8 * progress)
        Circle()
            .stroke(color.opacity(max(0, 1 - progress)), lineWidth: 3)
            .frame(width: size, height: size)
            .blur(radius: 1)
            .blendMode(.screen)
            .position(point)
    }

    private func judgementColor(_ j: Judgement) -> Color {
        Candy.judgement(j)
    }

    private func midiFor(lane: Int) -> UInt8? {
        guard lane >= 0 && lane < session.lanes.count else { return nil }
        return session.lanes[lane]
    }

    private func color(for note: ChartNote, fallback: Color) -> Color {
        if note.holdResult == .tooShort { return Candy.lemon }
        switch note.judged {
        case .perfect: return Candy.mint
        case .good:    return Candy.lemon
        case .miss:    return Candy.peach
        case .none:    return fallback
        }
    }

    private func keyColor(for midi: UInt8) -> Color {
        let palette: [Color] = [
            Candy.sky, Candy.bubblegum, Candy.mint,
            Candy.lemon, Candy.grape, Candy.peach,
        ]
        return palette[Int(midi) % palette.count]
    }

    private static func isBlack(_ midi: UInt8) -> Bool {
        [1, 3, 6, 8, 10].contains(Int(midi) % 12)
    }
}

/// 上窄下宽的梯形——用作"透视光柱"基础形状
private struct TrapezoidShape: Shape {
    let topWidth: CGFloat
    let bottomWidth: CGFloat

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let cx = rect.midX
        let topLeft  = CGPoint(x: cx - topWidth / 2, y: rect.minY)
        let topRight = CGPoint(x: cx + topWidth / 2, y: rect.minY)
        let botRight = CGPoint(x: cx + bottomWidth / 2, y: rect.maxY)
        let botLeft  = CGPoint(x: cx - bottomWidth / 2, y: rect.maxY)
        p.move(to: topLeft)
        p.addLine(to: topRight)
        p.addLine(to: botRight)
        p.addLine(to: botLeft)
        p.closeSubpath()
        return p
    }
}


// MARK: - 真实钢琴布局

/// 把当前曲目的音域扩展到完整的钢琴段（覆盖所有 lane + 余量），
/// 然后按真实钢琴布局排出白键 + 黑键。
struct PianoLayout {
    struct Key {
        let midi: UInt8
        let isBlack: Bool
        /// 屏幕坐标
        let x: CGFloat
        let width: CGFloat
        /// 在 session.lanes 中的索引（若该 midi 是曲目用到的）
        let laneIndex: Int?
    }

    let totalWidth: CGFloat
    let keyboardHeight: CGFloat
    let whiteW: CGFloat
    let blackW: CGFloat
    let blackH: CGFloat
    let lowestMIDI: UInt8
    let highestMIDI: UInt8
    let keys: [Key]
    /// midi → Key 索引
    private let midiIndex: [UInt8: Int]
    /// 当前曲目的 lane（按 laneIndex 排序）
    let laneKeys: [Key]

    init(lanes: [UInt8], totalWidth: CGFloat, keyboardHeight: CGFloat) {
        self.totalWidth = totalWidth
        self.keyboardHeight = keyboardHeight

        // 1. 决定显示范围：从曲目最低音的所在八度的 C，到最高音的所在八度的 B
        let minLane = lanes.min() ?? 60
        let maxLane = lanes.max() ?? 72
        let lowOctave = Int(minLane) / 12
        let highOctave = Int(maxLane) / 12
        let lowest = UInt8(lowOctave * 12)        // 该八度的 C
        let highest = UInt8(highOctave * 12 + 11) // 该八度的 B
        self.lowestMIDI = lowest
        self.highestMIDI = highest

        // 2. 数白键
        var whites: [UInt8] = []
        var blacks: [UInt8] = []
        for m in lowest...highest {
            if Self.isBlack(m) {
                blacks.append(m)
            } else {
                whites.append(m)
            }
        }
        let whiteCount = max(whites.count, 1)
        let whiteW = totalWidth / CGFloat(whiteCount)
        let blackW = whiteW * 0.6
        let blackH = keyboardHeight * 0.62
        self.whiteW = whiteW
        self.blackW = blackW
        self.blackH = blackH

        // 3. 装配 Key 列表（白键先，黑键后；黑键 x 在两白键之间）
        var keys: [Key] = []
        var midiIdx: [UInt8: Int] = [:]
        for (i, m) in whites.enumerated() {
            let lane = lanes.firstIndex(of: m)
            keys.append(Key(midi: m,
                            isBlack: false,
                            x: whiteW * CGFloat(i),
                            width: whiteW,
                            laneIndex: lane))
            midiIdx[m] = keys.count - 1
        }
        for m in blacks {
            // 黑键 x = 它左侧白键的右边缘
            let leftWhite = Self.nearestWhiteBelow(m)
            if let li = whites.firstIndex(of: leftWhite) {
                let lane = lanes.firstIndex(of: m)
                let cx = whiteW * (CGFloat(li) + 1)
                keys.append(Key(midi: m,
                                isBlack: true,
                                x: cx - blackW / 2,
                                width: blackW,
                                laneIndex: lane))
                midiIdx[m] = keys.count - 1
            }
        }
        self.keys = keys
        self.midiIndex = midiIdx
        self.laneKeys = lanes.compactMap { midi in
            keys.first { $0.midi == midi }
        }
    }

    func key(forMidi midi: UInt8) -> Key? {
        midiIndex[midi].map { keys[$0] }
    }

    func key(forLane laneIndex: Int) -> Key? {
        keys.first { $0.laneIndex == laneIndex }
    }

    /// 触摸点 → midi（黑键优先）
    func midiAt(_ p: CGPoint) -> UInt8? {
        guard p.x >= 0, p.x <= totalWidth, p.y >= 0, p.y <= keyboardHeight else { return nil }
        if p.y <= blackH {
            for key in keys where key.isBlack {
                if p.x >= key.x && p.x <= key.x + key.width {
                    return key.midi
                }
            }
        }
        for key in keys where !key.isBlack {
            if p.x >= key.x && p.x <= key.x + key.width {
                return key.midi
            }
        }
        return nil
    }

    static func isBlack(_ midi: UInt8) -> Bool {
        [1, 3, 6, 8, 10].contains(Int(midi) % 12)
    }

    private static func nearestWhiteBelow(_ midi: UInt8) -> UInt8 {
        var m = midi
        while isBlack(m) && m > 0 { m -= 1 }
        return m
    }
}

// MARK: - 下落区

private struct FallingArea: View {
    @ObservedObject var session: PracticeSession
    let layout: PianoLayout
    let fallHeight: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 1. 立体光锥：从屏幕顶（光源）斜射到琴键面，只对有待命中音符的 lane 显示
            ForEach(layout.laneKeys, id: \.midi) { key in
                let intensity = beamIntensity(forLane: laneIndex(for: key.midi))
                if intensity > 0.01 {
                    let topW = key.width * (key.isBlack ? 0.12 : 0.18)
                    let botW = key.width * (key.isBlack ? 0.7 : 0.94)
                    ZStack {
                        TrapezoidShape(topWidth: topW, bottomWidth: botW)
                            .fill(LinearGradient(colors: [keyColor(for: key.midi).opacity(0.0),
                                                          keyColor(for: key.midi).opacity(0.10 * intensity),
                                                          keyColor(for: key.midi).opacity(0.32 * intensity)],
                                                 startPoint: .top, endPoint: .bottom))
                            .frame(width: max(topW, botW), height: fallHeight)
                            .blendMode(.screen)
                        Ellipse()
                            .fill(RadialGradient(colors: [keyColor(for: key.midi).opacity(0.55 * intensity),
                                                          keyColor(for: key.midi).opacity(0.0)],
                                                 center: .center,
                                                 startRadius: 2,
                                                 endRadius: botW * 0.55))
                            .frame(width: botW * 1.1, height: 22)
                            .blendMode(.screen)
                            .offset(y: fallHeight / 2 - 8)
                    }
                    .position(x: key.x + key.width / 2, y: fallHeight / 2)
                }
            }

            // 2. 下落色块 + 前后拖尾
            ForEach(session.visibleNotes(), id: \.note.id) { item in
                if let key = layout.key(forLane: item.lane) {
                    blockTrail(item: item, key: key)
                }
                noteBlock(for: item)
            }

            // 4. 判定线
            judgementBar
                .frame(width: layout.totalWidth * 0.98, height: 7)
                .position(x: layout.totalWidth / 2, y: fallHeight - 3)

            // 5. 命中光晕
            if let flash = activeFlash(),
               let key = layout.key(forLane: flash.lane) {
                Circle()
                    .fill(color(for: flash.judgement))
                    .frame(width: key.width * 1.4, height: key.width * 1.4)
                    .blur(radius: 18)
                    .opacity(flash.alpha)
                    .blendMode(.screen)
                    .position(x: key.x + key.width / 2, y: fallHeight - 4)
                    .animation(.easeOut(duration: 0.45), value: flash.alpha)
            }
        }
        .frame(width: layout.totalWidth, height: fallHeight, alignment: .topLeading)
        .clipped()
    }

    private var judgementBar: some View {
        Capsule()
            .fill(Candy.peach)
            .overlay(Capsule().stroke(Candy.ink, lineWidth: 2))
    }

    @ViewBuilder
    private func noteBlock(for item: (note: ChartNote,
                                      progress: Double,
                                      lane: Int,
                                      lengthRatio: Double)) -> some View {
        if let key = layout.key(forLane: item.lane) {
            let height = max(24, CGFloat(item.lengthRatio) * fallHeight * 0.55)
            let bottomY = CGFloat(item.progress) * fallHeight
            let centerY = bottomY - height / 2
            let blockWidth = key.width - (key.isBlack ? 2 : 4)
            let baseColor = color(for: item.note, fallback: keyColor(for: key.midi))

            RoundedRectangle(cornerRadius: key.isBlack ? 6 : 10, style: .continuous)
                .fill(baseColor)
                .overlay(
                    RoundedRectangle(cornerRadius: key.isBlack ? 6 : 10, style: .continuous)
                        .stroke(Candy.ink, lineWidth: key.isBlack ? 1.5 : 2.5)
                )
                .overlay(alignment: .top) {
                    Capsule()
                        .fill(Color.white.opacity(0.7))
                        .frame(width: blockWidth * 0.5, height: 4)
                        .padding(.top, 5)
                }
                .frame(width: blockWidth, height: height)
                .shadow(color: Candy.ink.opacity(0.35), radius: 0, x: 2, y: 3)
                .position(x: key.x + key.width / 2, y: centerY)
                .zIndex(key.isBlack ? 2 : 1)
        }
    }

    private func laneIndex(for midi: UInt8) -> Int? {
        session.lanes.firstIndex(of: midi)
    }

    private func beamIntensity(forLane lane: Int?) -> Double {
        guard let lane else { return 0 }
        var maxIntensity: Double = 0
        for item in session.visibleNotes() where item.lane == lane {
            let p = item.progress
            let i: Double
            if p < 0.4 { i = 0 }
            else if p < 1.0 { i = (p - 0.4) / 0.6 }
            else if p < 1.25 { i = 1.0 - (p - 1.0) / 0.25 }
            else { i = 0 }
            if i > maxIntensity { maxIntensity = i }
        }
        return maxIntensity
    }

    /// 色块前后拖尾：上方淡入、下方淡出，让运动方向可视化
    @ViewBuilder
    private func blockTrail(item: (note: ChartNote,
                                   progress: Double,
                                   lane: Int,
                                   lengthRatio: Double),
                            key: PianoLayout.Key) -> some View {
        let blockBottomY = CGFloat(item.progress) * fallHeight
        let blockH = max(20, CGFloat(item.lengthRatio) * fallHeight * 0.4)
        let blockTopY = blockBottomY - blockH

        let trailUpH: CGFloat = min(140, fallHeight * 0.45)
        let trailUpTopY = max(0, blockTopY - trailUpH)
        Rectangle()
            .fill(LinearGradient(colors: [keyColor(for: key.midi).opacity(0.0),
                                          keyColor(for: key.midi).opacity(0.30)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: key.width * (key.isBlack ? 0.55 : 0.78),
                   height: blockTopY - trailUpTopY)
            .blendMode(.screen)
            .position(x: key.x + key.width / 2,
                      y: trailUpTopY + (blockTopY - trailUpTopY) / 2)

        let trailDnH: CGFloat = min(60, fallHeight * 0.2)
        let trailDnBotY = min(fallHeight, blockBottomY + trailDnH)
        Rectangle()
            .fill(LinearGradient(colors: [keyColor(for: key.midi).opacity(0.32),
                                          keyColor(for: key.midi).opacity(0.0)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: key.width * (key.isBlack ? 0.6 : 0.86),
                   height: trailDnBotY - blockBottomY)
            .blendMode(.screen)
            .position(x: key.x + key.width / 2,
                      y: blockBottomY + (trailDnBotY - blockBottomY) / 2)
    }

    private func nextLaneAboutToHit() -> (lane: Int, progress: Double)? {
        session.visibleNotes()
            .filter { $0.note.judged == nil }
            .max(by: { $0.progress < $1.progress })
            .map { ($0.lane, $0.progress) }
    }

    private func activeFlash() -> (lane: Int, judgement: Judgement, alpha: Double)? {
        guard let j = session.lastJudgement else { return nil }
        let dt = session.elapsed - session.lastJudgedAt
        guard dt < 0.45 else { return nil }
        guard let recent = session.notes.last(where: { $0.judged == j }),
              let lane = session.lanes.firstIndex(of: recent.midi)
        else { return nil }
        return (lane, j, max(0, 1 - dt / 0.45))
    }

    private func color(for note: ChartNote, fallback: Color) -> Color {
        if note.holdResult == .tooShort { return Candy.lemon }
        switch note.judged {
        case .perfect: return Candy.mint
        case .good:    return Candy.lemon
        case .miss:    return Candy.peach
        case .none:    return fallback
        }
    }

    private func color(for j: Judgement) -> Color {
        Candy.judgement(j)
    }

    private func keyColor(for midi: UInt8) -> Color {
        let palette: [Color] = [
            Candy.sky, Candy.bubblegum, Candy.mint,
            Candy.lemon, Candy.grape, Candy.peach,
        ]
        return palette[Int(midi) % palette.count]
    }
}

// MARK: - 真实样式钢琴键盘（完整两个八度，曲目 lane 标主题色）

private struct PianoKeyboardView: View {
    @ObservedObject var session: PracticeSession
    let layout: PianoLayout

    /// 当前按下的 midi（多指）
    @State private var activeMIDIs: Set<UInt8> = []

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 白键铺底
            ForEach(layout.keys.filter { !$0.isBlack }, id: \.midi) { key in
                whiteKey(key: key,
                         pressed: activeMIDIs.contains(key.midi),
                         glow: glowColor(for: key))
                    .frame(width: key.width - 2, height: layout.keyboardHeight - 4)
                    .position(x: key.x + key.width / 2,
                              y: layout.keyboardHeight / 2)
            }
            // 黑键叠加
            ForEach(layout.keys.filter { $0.isBlack }, id: \.midi) { key in
                blackKey(key: key,
                         pressed: activeMIDIs.contains(key.midi),
                         glow: glowColor(for: key))
                    .frame(width: key.width, height: layout.blackH)
                    .position(x: key.x + key.width / 2,
                              y: layout.blackH / 2)
            }
        }
        .frame(width: layout.totalWidth, height: layout.keyboardHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if let midi = layout.midiAt(value.location),
                       !activeMIDIs.contains(midi) {
                        for old in activeMIDIs { releaseMIDI(old) }
                        activeMIDIs = [midi]
                        pressMIDI(midi)
                    }
                }
                .onEnded { _ in
                    for midi in activeMIDIs { releaseMIDI(midi) }
                    activeMIDIs.removeAll()
                }
        )
    }

    /// 按下：如果是曲目 lane → 走 session 判定（含发声）；否则也独立发声
    private func pressMIDI(_ midi: UInt8) {
        if let lane = session.lanes.firstIndex(of: midi) {
            session.pressLaneOn(lane)
        } else {
            session.playSoundOnly(midi: midi)
        }
    }

    private func releaseMIDI(_ midi: UInt8) {
        if let lane = session.lanes.firstIndex(of: midi) {
            session.pressLaneOff(lane)
        }
    }

    /// 下落音符接近判定线时，对应键的预发光
    private func glowColor(for key: PianoLayout.Key) -> Color? {
        guard let laneIndex = key.laneIndex else { return nil }
        guard let upcoming = session.visibleNotes()
            .filter({ $0.note.judged == nil && $0.lane == laneIndex && $0.progress > 0.78 })
            .max(by: { $0.progress < $1.progress }) else { return nil }
        let intensity = (upcoming.progress - 0.78) / 0.22
        return Candy.lemon.opacity(min(1.0, intensity * 0.9))
    }

    @ViewBuilder
    private func whiteKey(key: PianoLayout.Key,
                          pressed: Bool,
                          glow: Color?) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7)
                .fill(LinearGradient(colors: pressed
                                     ? [Candy.lemon,
                                        Color(red: 0.98, green: 0.74, blue: 0.30)]
                                     : [.white, Color(red: 0.97, green: 0.95, blue: 0.90)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Candy.ink.opacity(0.45), lineWidth: 1.5)
                )
            // 曲目 lane 在键底加一条主题色彩带
            if key.laneIndex != nil {
                VStack {
                    Spacer()
                    Rectangle()
                        .fill(laneColor(for: key.midi))
                        .frame(height: 6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }
            if let glow {
                RoundedRectangle(cornerRadius: 7)
                    .fill(glow)
                    .blendMode(.screen)
            }
            VStack {
                Spacer()
                if isCKey(key.midi) {
                    // 给每个 C 标个八度，便于辨识音域
                    Text(noteName(key.midi))
                        .font(.candy(10, .bold))
                        .foregroundStyle(Candy.ink.opacity(0.55))
                        .padding(.bottom, 14)
                } else if key.laneIndex != nil {
                    Text(noteName(key.midi))
                        .font(.candy(10, .bold))
                        .foregroundStyle(Candy.ink.opacity(0.45))
                        .padding(.bottom, 14)
                }
            }
        }
        .shadow(color: Candy.ink.opacity(0.25), radius: 0, x: 1, y: 2)
    }

    @ViewBuilder
    private func blackKey(key: PianoLayout.Key,
                          pressed: Bool,
                          glow: Color?) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5)
                .fill(LinearGradient(colors: pressed
                                     ? [Candy.grape,
                                        Color(red: 0.50, green: 0.42, blue: 0.80)]
                                     : [Color(red: 0.34, green: 0.24, blue: 0.24),
                                        Candy.ink],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.white.opacity(0.22), lineWidth: 1)
                )
            if key.laneIndex != nil {
                VStack {
                    Spacer()
                    Rectangle()
                        .fill(laneColor(for: key.midi))
                        .frame(height: 5)
                }
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            if let glow {
                RoundedRectangle(cornerRadius: 5)
                    .fill(glow)
                    .blendMode(.screen)
            }
        }
        .shadow(color: Candy.ink.opacity(0.5), radius: 0, x: 1, y: 3)
    }

    private func laneColor(for midi: UInt8) -> Color {
        let palette: [Color] = [
            Candy.sky, Candy.bubblegum, Candy.mint,
            Candy.lemon, Candy.grape, Candy.peach,
        ]
        return palette[Int(midi) % palette.count]
    }

    private func isCKey(_ midi: UInt8) -> Bool {
        Int(midi) % 12 == 0
    }

    private func noteName(_ midi: UInt8) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let octave = Int(midi) / 12 - 1
        return "\(names[Int(midi) % 12])\(octave)"
    }
}
