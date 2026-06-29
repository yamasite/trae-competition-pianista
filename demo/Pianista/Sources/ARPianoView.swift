import SwiftUI
import ARKit
import RealityKit
import Combine

/// 通过"水平面检测 + 一次 VLM 校准"把虚拟音符锚到真实电子琴上。
/// 流程：
///   1. ARKit 开启 horizontal plane detection
///   2. 探测到稳定平面后，提示用户对准琴并点"识别琴键"
///   3. 当前帧 + 已知平面 → 上传 VLM → 拿到键盘四角的归一化图像坐标
///   4. ARKit 把这些 2D 点反投影到平面，得到世界坐标 → 生成 KeyboardLayout
///   5. 用 layout 在真实琴上方布置 5 条引导带和下落音符
struct ARPianoView: UIViewRepresentable {
    @ObservedObject var session: PracticeSession
    @ObservedObject var calibration: CalibrationState
    @ObservedObject var fingerTracker: FingerTracker
    let calibrator: VisionCalibrator
    let bridge: ARBridge

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(session: session,
                                      calibration: calibration,
                                      calibrator: calibrator,
                                      fingerTracker: fingerTracker)
        bridge.onRequestCapture = { [weak coordinator] in
            coordinator?.requestCapture()
        }
        return coordinator
    }

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: ARView, context: Context) {
        context.coordinator.refresh()
    }

    static func dismantleUIView(_ uiView: ARView, coordinator: Coordinator) {
        coordinator.detach()
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, ARSessionDelegate {

        private let session: PracticeSession
        private let calibration: CalibrationState
        private let calibrator: VisionCalibrator
        private let fingerTracker: FingerTracker

        private weak var arView: ARView?
        private var planeAnchor: ARPlaneAnchor?
        private var anchorEntity: AnchorEntity?
        private var laneEntities: [ModelEntity] = []
        /// 每条 lane 对应的指法数字 entity（lane 索引一一对应）。安装 lane 时一并生成，
        /// 由 `updateLaneHighlights` 根据 `session.fingeringEnabled` 切换 isEnabled。
        private var fingeringEntities: [ModelEntity] = []
        private var noteEntities: [UUID: ModelEntity] = [:]
        private var cancellables: Set<AnyCancellable> = []
        private var captureInFlight = false

        /// 演示用的 5 个白键音高（C D E F G）
        private var lanesMIDI: [UInt8] { session.lanes }
        private let fallHeight: Float = 0.25

        init(session: PracticeSession,
             calibration: CalibrationState,
             calibrator: VisionCalibrator,
             fingerTracker: FingerTracker) {
            self.session = session
            self.calibration = calibration
            self.calibrator = calibrator
            self.fingerTracker = fingerTracker
        }

        func attach(to view: ARView) {
            arView = view
            view.session.delegate = self

            let config = ARWorldTrackingConfiguration()
            config.planeDetection = [.horizontal]
            config.environmentTexturing = .automatic
            view.session.run(config, options: [.resetTracking, .removeExistingAnchors])

            session.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.refresh() }
                .store(in: &cancellables)

            // 指尖移动也驱动 lane 高亮刷新（hover echo 才能在不按下时也亮起）
            fingerTracker.$fingerObservations
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.refresh() }
                .store(in: &cancellables)

            // 切歌时如果已有 layout，按新 lanes 重建引导带（数量/位置随曲目变）
            session.$currentSong
                .dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard let self, let layout = self.calibration.layout else { return }
                    self.installLanes(for: layout)
                }
                .store(in: &cancellables)

            // 把摄像头交给 FingerTracker，并接管按下/松开事件
            fingerTracker.bind(arView: view)
            fingerTracker.onPress = { [weak self] midi, _ in
                self?.handleFingerPress(midi: midi)
            }
            fingerTracker.onRelease = { [weak self] midi, _ in
                self?.handleFingerRelease(midi: midi)
            }
        }

        func detach() {
            cancellables.removeAll()
            arView?.session.pause()
            anchorEntity?.removeFromParent()
            anchorEntity = nil
            laneEntities.removeAll()
            fingeringEntities.removeAll()
            noteEntities.removeAll()
            fingerTracker.onPress = nil
            fingerTracker.onRelease = nil
            fingerTracker.reset()
        }

        // MARK: - 公开：UI 调用

        /// 用户点击"识别琴键"按钮时调用。
        func requestCapture() {
            guard !captureInFlight,
                  let view = arView,
                  let frame = view.session.currentFrame,
                  let plane = planeAnchor else {
                calibration.failCapture(reason: "尚未识别到水平面")
                return
            }
            captureInFlight = true

            let image = UIImage(pixelBuffer: frame.capturedImage)
            let viewSize = view.bounds.size
            let orientation = view.window?.windowScene?.interfaceOrientation ?? .landscapeRight
            guard let snapshot = image else {
                captureInFlight = false
                calibration.failCapture(reason: "无法获取当前画面")
                return
            }
            calibration.beginCapture(snapshot: snapshot)

            Task { [weak self] in
                guard let self else { return }
                #if DEBUG
                print("[VLM] sending request to Ark…")
                #endif
                do {
                    let observation = try await self.calibrator.detectKeyboard(in: snapshot)
                    #if DEBUG
                    print("[VLM] got observation: corners=\(observation.corners.count)")
                    #endif
                    await MainActor.run {
                        self.applyCalibration(observation: observation,
                                              frame: frame,
                                              viewSize: viewSize,
                                              orientation: orientation,
                                              plane: plane)
                    }
                } catch {
                    #if DEBUG
                    print("[VLM] failed: \(error.localizedDescription)")
                    #endif
                    await MainActor.run {
                        self.captureInFlight = false
                        self.calibration.failCapture(reason: error.localizedDescription)
                    }
                }
            }
        }

        // MARK: - ARSessionDelegate

        func session(_ arSession: ARSession, didAdd anchors: [ARAnchor]) {
            for anchor in anchors {
                if let plane = anchor as? ARPlaneAnchor, plane.alignment == .horizontal {
                    if planeAnchor == nil || planeExtent(plane) > planeExtent(planeAnchor!) {
                        planeAnchor = plane
                        calibration.markPlaneReady()
                    }
                }
            }
        }

        func session(_ arSession: ARSession, didUpdate anchors: [ARAnchor]) {
            for anchor in anchors {
                if let plane = anchor as? ARPlaneAnchor,
                   plane.identifier == planeAnchor?.identifier {
                    planeAnchor = plane
                }
            }
        }

        /// 每帧入口：喂给 FingerTracker 做真手指识别。
        /// 真接了 MIDI 硬件时关闭视觉判定，避免重复 noteOn。
        func session(_ arSession: ARSession, didUpdate frame: ARFrame) {
            guard !session.midiConnected else { return }
            guard calibration.phase == .ready else { return }
            guard let view = arView else { return }
            let viewSize = view.bounds.size
            guard viewSize.width > 0, viewSize.height > 0 else { return }
            let orientation = view.window?.windowScene?.interfaceOrientation ?? .landscapeRight
            fingerTracker.ingest(frame: frame, viewSize: viewSize, orientation: orientation)
        }

        // MARK: - FingerTracker → PracticeSession 桥接

        /// 真手指按下某个 MIDI：
        /// - 若该 MIDI 是当前曲目的 lane，则走 pressLaneOn 参与判定
        /// - 否则只播放声音（保持"乱按也有声"的反馈，但不影响计分）
        private func handleFingerPress(midi: UInt8) {
            guard !session.midiConnected else { return }
            if let lane = session.lanes.firstIndex(of: midi) {
                session.pressLaneOn(lane)
            } else {
                session.playSoundOnly(midi: midi)
            }
        }

        private func handleFingerRelease(midi: UInt8) {
            guard !session.midiConnected else { return }
            if let lane = session.lanes.firstIndex(of: midi) {
                session.pressLaneOff(lane)
            }
        }

        // MARK: - 校准结果应用

        private func applyCalibration(observation: VLMKeyboardObservation,
                                      frame: ARFrame,
                                      viewSize: CGSize,
                                      orientation: UIInterfaceOrientation,
                                      plane: ARPlaneAnchor) {
            // 把 VLM 输出的归一化坐标，转换成 ARKit 反投影所需的视图坐标
            let worldCorners = observation.corners.compactMap { norm -> SIMD3<Float>? in
                let viewPoint = CGPoint(x: norm.x * viewSize.width,
                                        y: norm.y * viewSize.height)
                return unproject(viewPoint,
                                 viewSize: viewSize,
                                 orientation: orientation,
                                 frame: frame,
                                 plane: plane)
            }
            guard worldCorners.count == 4 else {
                captureInFlight = false
                calibration.failCapture(reason: "无法把识别结果投影到平面")
                return
            }

            // VLM 约定：左上、右上、右下、左下
            let topLeft = worldCorners[0]
            let topRight = worldCorners[1]
            let bottomRight = worldCorners[2]
            let bottomLeft = worldCorners[3]

            // 取上沿中点和下沿中点作为左右"边缘" —— 更稳定（避免单个角点漂移）
            let leftEdge = (topLeft + bottomLeft) * 0.5
            let rightEdge = (topRight + bottomRight) * 0.5

            // 前后边中点 → 键盘实际深度（白键的"长边"长度），让 lane 视觉跟随真实琴尺寸
            let frontMid = (bottomLeft + bottomRight) * 0.5
            let backMid = (topLeft + topRight) * 0.5
            let keyboardDepth = max(simd_distance(frontMid, backMid), 0.04)  // 至少 4cm 兜底

            let centerC: SIMD3<Float>? = observation.centerC.flatMap { norm in
                let viewPoint = CGPoint(x: norm.x * viewSize.width,
                                        y: norm.y * viewSize.height)
                return unproject(viewPoint,
                                 viewSize: viewSize,
                                 orientation: orientation,
                                 frame: frame,
                                 plane: plane)
            }

            let octaveUpC: SIMD3<Float>? = observation.octaveUpC.flatMap { norm in
                let viewPoint = CGPoint(x: norm.x * viewSize.width,
                                        y: norm.y * viewSize.height)
                return unproject(viewPoint,
                                 viewSize: viewSize,
                                 orientation: orientation,
                                 frame: frame,
                                 plane: plane)
            }

            let layout = KeyboardLayout(
                leftEdgeWorld: leftEdge,
                rightEdgeWorld: rightEdge,
                centerCWorld: centerC,
                octaveUpCWorld: octaveUpC,
                whiteKeyCount: observation.whiteKeyCount,
                keyboardDepth: keyboardDepth,
                planeTransform: plane.transform
            )

            #if DEBUG
            let c4Tag = centerC != nil ? "✓" : "✗"
            let c5Tag = octaveUpC != nil ? "✓" : "✗"
            let fallbackPitch = simd_distance(leftEdge, rightEdge) / Float(max(observation.whiteKeyCount, 1))
            print("[VLM] layout: C4=\(c4Tag) C5=\(c5Tag) whiteKeys=\(observation.whiteKeyCount) pitch=\(layout.whiteKeyPitch)m depth=\(keyboardDepth)m (fallback pitch=\(fallbackPitch)m)")
            #endif

            installLanes(for: layout)
            calibration.finishCapture(layout: layout)
            fingerTracker.updateLayout(layout, plane: plane)
            captureInFlight = false
        }

        private func installLanes(for layout: KeyboardLayout) {
            guard let view = arView else { return }
            anchorEntity?.removeFromParent()
            laneEntities.removeAll()
            fingeringEntities.removeAll()
            noteEntities.removeAll()

            // 把锚点固定到 layout.planeTransform 的原点；后续位置都用世界坐标设置
            let anchor = AnchorEntity(world: layout.planeTransform)
            view.scene.addAnchor(anchor)

            let pitch = layout.whiteKeyPitch
            // 让 lane 视觉跟随实际白键长度（迷你/玩具/标准琴都贴合），并留一点边距避免盖到键盘外壳
            let laneDepth = layout.keyboardDepth * 0.85
            // ARKit 给水平面的 transform 是任意 yaw 旋转的（plane.local X/Z 跟琴键左右方向无关）。
            // 这里算出"X=lateralAxis, Y=平面法线, Z=depthAxis"相对于 anchor 局部的旋转，
            // 让 box 的宽边真正沿着琴键长方向。
            let laneOrientation = Self.localOrientation(for: layout)
            #if DEBUG
            let span = simd_distance(layout.leftEdgeWorld, layout.rightEdgeWorld)
            print("[VLM] installLanes pitch=\(pitch)m span=\(span)m whiteKeys=\(layout.whiteKeyCount) lanes=\(lanesMIDI.count) laneDepth=\(laneDepth)m")
            #endif
            for (laneIdx, midi) in lanesMIDI.enumerated() {
                let world = layout.worldPosition(forWhiteKey: midi)
                let lane = ModelEntity(
                    mesh: .generateBox(size: SIMD3<Float>(pitch * 0.85, 0.001, laneDepth),
                                       cornerRadius: 0.005),
                    materials: [UnlitMaterial(color: UIColor(white: 1, alpha: 0.85))]
                )
                lane.position = anchor.convert(position: world, from: nil) + SIMD3(0, 0.002, 0)
                lane.orientation = laneOrientation
                anchor.addChild(lane)
                laneEntities.append(lane)

                // 指法 1-5：放在 lane 上方靠近玩家一侧的位置，平躺贴在琴面上
                // generateText 默认在 XY 平面挤出 Z 厚度；用 -90° 绕 X 让"字面"朝上
                let fingerEntity = makeFingeringEntity(forLane: laneIdx,
                                                       pitch: pitch,
                                                       laneDepth: laneDepth)
                fingerEntity.isEnabled = session.fingeringEnabled && session.canShowFingering
                lane.addChild(fingerEntity)
                fingeringEntities.append(fingerEntity)
            }
            #if DEBUG
            if let first = laneEntities.first {
                print("[VLM] first lane local=\(first.position) orient=\(laneOrientation.vector)")
            }
            #endif

            anchorEntity = anchor
        }

        /// 生成"1~5 指法数字"的 3D 文字 entity，挂在 lane 子节点（继承 lane 的位置/朝向）。
        /// 返回时已经把字面摆平（朝上），并平移到 lane 靠近玩家一侧的 1/3 处——
        /// 让数字落在白键前段（玩家手指真实落点附近），既不挡音符又方便看。
        private func makeFingeringEntity(forLane laneIdx: Int,
                                         pitch: Float,
                                         laneDepth: Float) -> ModelEntity {
            let finger = session.fingerNumber(for: laneIdx) ?? (laneIdx + 1)
            // 字高 ≈ 白键宽的 60%（再小就看不清，再大就遮住 lane）
            let fontSize = CGFloat(pitch * 0.6)
            let mesh = MeshResource.generateText(
                "\(finger)",
                extrusionDepth: 0.0008,
                font: .systemFont(ofSize: fontSize, weight: .black),
                containerFrame: .zero,
                alignment: .center,
                lineBreakMode: .byTruncatingTail
            )
            let entity = ModelEntity(mesh: mesh,
                                     materials: [UnlitMaterial(color: Self.fingerColor(forLane: laneIdx))])
            // generateText 的 bounds 原点在左下，居中需要把它平移
            let bounds = mesh.bounds
            let center = bounds.center
            // 1. 把文字本地原点平移到几何中心（这样旋转/位移以"字心"为锚）
            // 2. -90° 绕 X，让 XY 字面平躺到 lane 表面（XZ 平面）
            // 3. 略抬高 1.5mm 避免和 lane 同面 z-fight
            // 4. 沿 lane 的"深度"方向（local Z）推到玩家身侧 +laneDepth*0.32
            //    （lane 局部坐标里 +Z 是 depthAxis；琴键长方向 ≈ 玩家身侧 → 琴体内侧，
            //     具体哪一向取决于 localOrientation 的右手系结果，但因为我们用对称矩形就不挑边）
            entity.transform.translation = SIMD3<Float>(-center.x, 0.0015, laneDepth * 0.32 - center.y)
            entity.orientation = simd_quatf(angle: -.pi / 2, axis: SIMD3<Float>(1, 0, 0))
            return entity
        }

        private static func fingerColor(forLane laneIdx: Int) -> UIColor {
            // 1=拇指(粉) 2=食指(橙) 3=中指(黄) 4=无名(蓝) 5=小指(紫)——糖果色系
            switch laneIdx {
            case 0: return UIColor(red: 0.98, green: 0.45, blue: 0.65, alpha: 1)
            case 1: return UIColor(red: 1.0,  green: 0.62, blue: 0.32, alpha: 1)
            case 2: return UIColor(red: 1.0,  green: 0.82, blue: 0.25, alpha: 1)
            case 3: return UIColor(red: 0.35, green: 0.65, blue: 1.0,  alpha: 1)
            default: return UIColor(red: 0.70, green: 0.45, blue: 1.0,  alpha: 1)
            }
        }

        /// 计算"X = lateralAxis、Y = 平面法线、Z = depthAxis"相对于 anchor（planeTransform）的局部旋转。
        /// 直接给 ModelEntity.orientation 用——这样 generateBox 的 X 边就真的沿着琴键左右方向，
        /// Z 边就沿着琴键长度方向，而不是 ARKit 给平面随便挑的 yaw。
        private static func localOrientation(for layout: KeyboardLayout) -> simd_quatf {
            let pt = layout.planeTransform
            let yWorld = SIMD3<Float>(pt.columns.1.x, pt.columns.1.y, pt.columns.1.z)
            let yLen = simd_length(yWorld)
            let yAxis = yLen > 0 ? yWorld / yLen : SIMD3<Float>(0, 1, 0)
            let xAxis = simd_normalize(layout.lateralAxis)
            // 右手系：X × Y = Z；这里的 Z 是"沿琴键长方向"的某一向（具体朝向不重要，box 对称）
            var zAxis = simd_cross(xAxis, yAxis)
            let zLen = simd_length(zAxis)
            zAxis = zLen > 0 ? zAxis / zLen : SIMD3<Float>(0, 0, 1)
            // 再正交化 Y，防止 lateralAxis 与 yAxis 不严格垂直
            let yFinal = simd_normalize(simd_cross(zAxis, xAxis))
            let worldRotMat = simd_float3x3(columns: (xAxis, yFinal, zAxis))
            let worldRot = simd_quatf(worldRotMat)

            let anchorRotMat = simd_float3x3(columns: (
                SIMD3<Float>(pt.columns.0.x, pt.columns.0.y, pt.columns.0.z),
                SIMD3<Float>(pt.columns.1.x, pt.columns.1.y, pt.columns.1.z),
                SIMD3<Float>(pt.columns.2.x, pt.columns.2.y, pt.columns.2.z)
            ))
            let anchorRot = simd_quatf(anchorRotMat)
            return anchorRot.inverse * worldRot
        }

        // MARK: - 每帧同步音符

        func refresh() {
            guard let anchor = anchorEntity, let layout = calibration.layout else { return }

            let visible = session.visibleNotes()
            #if DEBUG
            if visible.isEmpty {
                // 一旦校准完毕，正常应该立刻看到 noteFallDuration 内的音符。
                // 持续 empty = chart clock 没启动 / 谱面为空 / leadIn 太长。
                struct Once { nonisolated(unsafe) static var logged = false }
                if !Once.logged {
                    Once.logged = true
                    print("[VLM] refresh: visibleNotes empty (isPlaying=\(session.isPlaying) elapsed=\(session.elapsed) notes=\(session.notes.count))")
                }
            }
            #endif
            let visibleIDs = Set(visible.map { $0.note.id })
            for (id, entity) in noteEntities where !visibleIDs.contains(id) {
                entity.removeFromParent()
                noteEntities.removeValue(forKey: id)
            }

            for item in visible {
                guard lanesMIDI.indices.contains(item.lane) else { continue }
                let midi = lanesMIDI[item.lane]
                let baseWorld = layout.worldPosition(forWhiteKey: midi)
                let basePos = anchor.convert(position: baseWorld, from: nil)
                let y = fallHeight * Float(1 - item.progress)
                // 时值映射到 Y 方向高度（朝上方向），长音符变成"高柱子"
                let noteHeight = max(0.012, Float(item.lengthRatio) * fallHeight * 0.5)
                let baseWidth = layout.whiteKeyPitch * 0.7

                let entity: ModelEntity
                if let existing = noteEntities[item.note.id] {
                    entity = existing
                    // 时值不变，但重用时仍要保持原 mesh
                } else {
                    entity = ModelEntity(
                        mesh: .generateBox(
                            size: SIMD3<Float>(baseWidth, noteHeight, baseWidth),
                            cornerRadius: 0.006),
                        materials: [colorMaterial(for: item.note)]
                    )
                    anchor.addChild(entity)
                    noteEntities[item.note.id] = entity
                }
                // 让方块底部贴齐"判定线（y=0 平面 + 0.012m 抬升）+ 下落量"
                entity.position = basePos + SIMD3(0, y + noteHeight * 0.5 + 0.002, 0)
                if let model = entity.model {
                    var mutable = model
                    mutable.materials = [colorMaterial(for: item.note)]
                    entity.model = mutable
                }
            }

            updateLaneHighlights()
        }

        private func updateLaneHighlights() {
            guard !laneEntities.isEmpty else { return }
            let now = session.elapsed

            // C. 指尖悬停在哪条 lane 上方？（不必按下，hover 就亮）
            //    复用 FingerTracker 反查出的 MIDI——只要它落在 session.lanes 范围里就算这条 lane
            let hoveredLanes: Set<Int> = Set(fingerTracker.fingerObservations.compactMap { obs in
                guard let obs, let midi = obs.midi else { return nil }
                return lanesMIDI.firstIndex(of: midi)
            })

            // B. 每条 lane 取"最临近判定线的未判定音符"的 progress，作为"接近度"
            var proximityByLane: [Int: Double] = [:]
            for item in session.visibleNotes() where item.note.judged == nil {
                let current = proximityByLane[item.lane] ?? 0
                proximityByLane[item.lane] = max(current, item.progress)
            }

            // A. 每条 lane 找出最近 0.45s 内被判定的音符，提供 (judgement, 残留强度 0~1)
            //    通过 ChartNote.judgedAt 反查——比单一 session.lastJudgement 更精确（能区分多条 lane 同帧命中）
            var flashByLane: [Int: (Judgement, Double)] = [:]
            let flashDuration: TimeInterval = 0.45
            for note in session.notes {
                guard let j = note.judged, let at = note.judgedAt else { continue }
                let age = now - at
                guard age >= 0, age < flashDuration,
                      let lane = lanesMIDI.firstIndex(of: note.midi) else { continue }
                let strength = 1.0 - age / flashDuration
                if let existing = flashByLane[lane], existing.1 >= strength { continue }
                flashByLane[lane] = (j, strength)
            }

            for (idx, lane) in laneEntities.enumerated() {
                let proximity = proximityByLane[idx] ?? 0
                let isHovered = hoveredLanes.contains(idx)
                let flash = flashByLane[idx]

                var color = UIColor(white: 1, alpha: 1)
                var alpha: CGFloat = 0.30

                // B. 接近：progress ∈ [0.55, 1.0] 时把 alpha 从 0.30 抬到 0.90
                if proximity > 0.55 {
                    let t = min(1.0, (proximity - 0.55) / 0.45)
                    alpha = 0.30 + CGFloat(t) * 0.60
                }

                // C. 指尖悬停：转蓝调，alpha 不低于 0.75
                if isHovered {
                    color = UIColor(red: 0.45, green: 0.80, blue: 1.0, alpha: 1)
                    alpha = max(alpha, 0.75)
                }

                // A. 命中爆点：判定色压过其它，残留强度驱动 alpha + Y 缩放（lane 被"顶起来"）
                var pulseY: Float = 1.0
                if let (j, t) = flash {
                    switch j {
                    case .perfect: color = UIColor(red: 0.40, green: 0.95, blue: 0.55, alpha: 1)
                    case .good:    color = UIColor(red: 1.0,  green: 0.85, blue: 0.30, alpha: 1)
                    case .miss:    color = UIColor(red: 1.0,  green: 0.45, blue: 0.45, alpha: 1)
                    }
                    alpha = 0.6 + CGFloat(t) * 0.4
                    // lane 厚度 0.001m，scale.y = 25 → 抬到 ≈ 2.5cm，命中那一刻像键被按响后浮起来
                    pulseY = 1.0 + Float(t) * 24
                }
                lane.scale.y = pulseY
                lane.model?.materials = [UnlitMaterial(color: color.withAlphaComponent(alpha))]
            }

            // F. 指法数字：只在用户开启 + lanes 数量 <= 5 时可见。
            //    切换是廉价的 isEnabled flag，不需要重建 entity。
            let showFingering = session.fingeringEnabled && session.canShowFingering
            for (idx, entity) in fingeringEntities.enumerated() {
                if entity.isEnabled != showFingering {
                    entity.isEnabled = showFingering
                }
                _ = idx
            }
        }

        private func colorMaterial(for note: ChartNote) -> RealityKit.Material {
            if note.holdResult == .tooShort {
                return UnlitMaterial(color: UIColor.systemOrange.withAlphaComponent(0.8))
            }
            switch note.judged {
            case .perfect: return UnlitMaterial(color: UIColor.systemGreen.withAlphaComponent(0.85))
            case .good:    return UnlitMaterial(color: UIColor.systemYellow.withAlphaComponent(0.85))
            case .miss:    return UnlitMaterial(color: UIColor.systemRed.withAlphaComponent(0.6))
            case .none:    return UnlitMaterial(color: UIColor(red: 0.42, green: 0.65, blue: 1.0, alpha: 0.9))
            }
        }

        // MARK: - 2D 视图点 → 平面上的世界点

        private func unproject(_ viewPoint: CGPoint,
                               viewSize: CGSize,
                               orientation: UIInterfaceOrientation,
                               frame: ARFrame,
                               plane: ARPlaneAnchor) -> SIMD3<Float>? {
            // ARKit 提供的"反投影到平面"工具：构造一条从相机出发的射线，与平面求交
            let normalized = CGPoint(x: viewPoint.x / viewSize.width,
                                     y: viewPoint.y / viewSize.height)
            let displayTransform = frame.displayTransform(for: orientation, viewportSize: viewSize)
            let invertedDisplay = displayTransform.inverted()
            let imagePoint = normalized.applying(invertedDisplay)

            // 用 ARView.raycast 反投影到平面
            guard let arView = arView else { return nil }
            let results = arView.raycast(from: viewPoint,
                                         allowing: .existingPlaneGeometry,
                                         alignment: .horizontal)
            if let result = results.first {
                let t = result.worldTransform
                return SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            }

            // Fallback：用 unprojectPoint 显式算射线 ∩ 平面
            _ = imagePoint
            return rayPlaneIntersection(viewPoint: viewPoint,
                                        viewSize: viewSize,
                                        frame: frame,
                                        plane: plane)
        }

        private func rayPlaneIntersection(viewPoint: CGPoint,
                                          viewSize: CGSize,
                                          frame: ARFrame,
                                          plane: ARPlaneAnchor) -> SIMD3<Float>? {
            let cameraTransform = frame.camera.transform
            let origin = SIMD3<Float>(cameraTransform.columns.3.x,
                                       cameraTransform.columns.3.y,
                                       cameraTransform.columns.3.z)
            // 用视图坐标→ NDC → 相机空间方向
            let ndc = SIMD2<Float>(Float((viewPoint.x / viewSize.width) * 2 - 1),
                                    Float(1 - (viewPoint.y / viewSize.height) * 2))
            let intrinsics = frame.camera.intrinsics
            let fx = intrinsics.columns.0.x
            let fy = intrinsics.columns.1.y
            let dirCam = simd_normalize(SIMD3<Float>(ndc.x / fx, ndc.y / fy, -1))
            let dirWorld = simd_normalize(SIMD3<Float>(
                (cameraTransform * SIMD4<Float>(dirCam, 0)).x,
                (cameraTransform * SIMD4<Float>(dirCam, 0)).y,
                (cameraTransform * SIMD4<Float>(dirCam, 0)).z
            ))

            let planeY = plane.transform.columns.3.y
            let denom = dirWorld.y
            guard abs(denom) > 1e-4 else { return nil }
            let t = (planeY - origin.y) / denom
            guard t > 0 else { return nil }
            return origin + dirWorld * t
        }

        private func planeExtent(_ plane: ARPlaneAnchor) -> Float {
            plane.planeExtent.width * plane.planeExtent.height
        }
    }
}

// MARK: - UIImage(pixelBuffer:) 便利初始化

import CoreVideo
import CoreImage

extension UIImage {
    convenience init?(pixelBuffer: CVPixelBuffer) {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let context = CIContext()
        guard let cg = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        self.init(cgImage: cg)
    }
}
