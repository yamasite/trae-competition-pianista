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
                do {
                    let observation = try await self.calibrator.detectKeyboard(in: snapshot)
                    await MainActor.run {
                        self.applyCalibration(observation: observation,
                                              frame: frame,
                                              viewSize: viewSize,
                                              orientation: orientation,
                                              plane: plane)
                    }
                } catch {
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

            let centerC: SIMD3<Float>? = observation.centerC.flatMap { norm in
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
                whiteKeyCount: observation.whiteKeyCount,
                planeTransform: plane.transform
            )

            installLanes(for: layout)
            calibration.finishCapture(layout: layout)
            fingerTracker.updateLayout(layout, plane: plane)
            captureInFlight = false
        }

        private func installLanes(for layout: KeyboardLayout) {
            guard let view = arView else { return }
            anchorEntity?.removeFromParent()
            laneEntities.removeAll()
            noteEntities.removeAll()

            // 把锚点固定到 layout.planeTransform 的原点；后续位置都用世界坐标设置
            let anchor = AnchorEntity(world: layout.planeTransform)
            view.scene.addAnchor(anchor)

            let pitch = layout.whiteKeyPitch
            for midi in lanesMIDI {
                let world = layout.worldPosition(forWhiteKey: midi)
                let lane = ModelEntity(
                    mesh: .generateBox(size: SIMD3<Float>(pitch * 0.85, 0.001, 0.18),
                                       cornerRadius: 0.005),
                    materials: [UnlitMaterial(color: UIColor(white: 1, alpha: 0.22))]
                )
                lane.position = anchor.convert(position: world, from: nil) + SIMD3(0, 0.002, 0)
                anchor.addChild(lane)
                laneEntities.append(lane)
            }

            anchorEntity = anchor
        }

        // MARK: - 每帧同步音符

        func refresh() {
            guard let anchor = anchorEntity, let layout = calibration.layout else { return }

            let visible = session.visibleNotes()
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
            let upcomingLane = session.visibleNotes()
                .filter { $0.note.judged == nil }
                .max(by: { $0.progress < $1.progress })?
                .lane
            for (idx, lane) in laneEntities.enumerated() {
                let alpha: CGFloat = idx == upcomingLane ? 0.6 : 0.22
                lane.model?.materials = [UnlitMaterial(color: UIColor(white: 1, alpha: alpha))]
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
