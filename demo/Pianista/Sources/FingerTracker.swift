import Foundation
import Vision
import ARKit
import RealityKit
import Combine
import QuartzCore
import UIKit

/// "真手指弹真琴" 的核心：
/// 输入 = ARFrame（摄像头画面 + 平面 + 相机位姿）
/// 输出 = 10 个手指槽的 (3D 位置 / 命中的 MIDI / 是否按下) + 按下事件
///
/// 工作流：
///   1. VNDetectHumanHandPoseRequest 抽取最多 2 只手、每只 5 个指尖（2D 图像坐标，0~1）
///   2. 转视图坐标，再 raycast 到 KeyboardLayout 所在的平面 → 3D 世界坐标
///   3. KeyboardLayout.worldToLocal 把世界坐标转到琴面局部系
///   4. 用 height（离琴面距离）做按下/松开有限状态机：
///        idle    → height < 1.0cm 且持续 2 帧 → pressed → 发 onPress(midi)
///        pressed → height < 1.5cm           → holding (保持)
///        holding → height > 2.0cm           → idle    → 发 onRelease(midi)
///   5. 每根手指独立 FSM，互不干扰；切键时先 off 再 on
@MainActor
final class FingerTracker: ObservableObject {

    // MARK: - 对外发布的状态

    /// 当前帧 10 个手指槽的最新观测（用于 HUD 可视化）。
    /// nil = 这根手指本帧没被检测到 / 不在琴面上方。
    @Published private(set) var fingerObservations: [FingerObservation?] = Array(repeating: nil,
                                                                                  count: 10)
    /// 最近一次手部姿态识别失败的原因（HUD 显示用），nil = 正常
    @Published private(set) var lastError: String?

    /// 当某根手指按下识别为某个 MIDI 时，回调 (midi, fingerIndex)
    var onPress: ((UInt8, Int) -> Void)?
    /// 当某根手指松开时，回调 (midi, fingerIndex)
    var onRelease: ((UInt8, Int) -> Void)?

    // MARK: - 调参

    /// 接触阈值：指尖到琴面距离小于此值才进入"按下候选"
    private let contactHeight: Float = 0.012   // 1.2cm
    /// 松开阈值：必须远离到此距离才发 onRelease
    private let releaseHeight: Float = 0.022   // 2.2cm
    /// 进入"按下"前需要的连续帧数（去抖）
    private let pressConfirmFrames: Int = 2
    /// 抽帧节流：每隔 N 帧跑一次 Vision（30→15fps）
    private let frameStride: Int = 2

    // MARK: - 内部

    private var frameCounter: Int = 0
    private weak var arView: ARView?
    private var keyboardLayout: KeyboardLayout?
    private var planeAnchor: ARPlaneAnchor?
    private let visionQueue = DispatchQueue(label: "pianista.vision",
                                            qos: .userInitiated)
    /// 上一次 Vision 请求还没结束时跳过新帧——避免堆积
    private var visionInFlight = false

    /// 10 个手指槽（0..4 = 左手拇~小，5..9 = 右手拇~小）的 FSM 状态
    private var fingerStates: [FingerState] = (0..<10).map { _ in FingerState() }

    // MARK: - 配置

    func bind(arView: ARView) {
        self.arView = arView
    }

    func updateLayout(_ layout: KeyboardLayout, plane: ARPlaneAnchor) {
        self.keyboardLayout = layout
        self.planeAnchor = plane
    }

    func reset() {
        // 强制释放所有当前 hold——避免下游残留 noteOn
        for (i, state) in fingerStates.enumerated() {
            if state.phase == .pressed || state.phase == .holding,
               let midi = state.currentMIDI {
                onRelease?(midi, i)
            }
        }
        fingerStates = (0..<10).map { _ in FingerState() }
        fingerObservations = Array(repeating: nil, count: 10)
    }

#if DEBUG
    /// 调试注入：绕过 Vision / raycast，直接把构造好的 10 槽观测喂进 FSM。
    /// 每调用一次 = 推进一帧（不走 frameStride 抽帧），用于模拟器上验证按下/松开逻辑。
    /// `slots` 不足 10 个时尾部补 nil；多于 10 个截断。
    func ingestSimulated(slots: [FingerObservation?]) {
        let now = CACurrentMediaTime()
        var padded = slots
        if padded.count < 10 {
            padded += Array(repeating: nil, count: 10 - padded.count)
        } else if padded.count > 10 {
            padded = Array(padded.prefix(10))
        }
        for slot in 0..<10 {
            updateFingerState(slot: slot, observation: padded[slot], at: now)
        }
        fingerObservations = padded
    }
#endif

    // MARK: - 每帧入口

    /// ARSessionDelegate 在 `session(_:didUpdate frame:)` 里每帧调用这里。
    /// 我们抽帧 + 异步跑 Vision，结果回主线程更新 FSM。
    func ingest(frame: ARFrame, viewSize: CGSize, orientation: UIInterfaceOrientation) {
        frameCounter &+= 1
        guard frameCounter % frameStride == 0 else { return }
        guard !visionInFlight else { return }
        // 没有 layout 时不工作——校准还没完成
        guard keyboardLayout != nil else { return }

        let pixelBuffer = frame.capturedImage
        let capturedAt = CACurrentMediaTime()
        // ARFrame 的 capturedImage 默认是相机原生方向（landscapeRight 上为 .right）
        let visionOrientation = Self.visionOrientation(for: orientation)
        visionInFlight = true

        visionQueue.async { [weak self] in
            guard let self = self else { return }
            let request = VNDetectHumanHandPoseRequest()
            request.maximumHandCount = 2
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer,
                                                orientation: visionOrientation,
                                                options: [:])
            do {
                try handler.perform([request])
                let observations = request.results ?? []
                let tips = Self.extractFingerTips(from: observations)
                Task { @MainActor in
                    self.processFingerTips(tips,
                                           frame: frame,
                                           viewSize: viewSize,
                                           orientation: orientation,
                                           capturedAt: capturedAt)
                    self.visionInFlight = false
                }
            } catch {
                Task { @MainActor in
                    self.lastError = error.localizedDescription
                    self.visionInFlight = false
                }
            }
        }
    }

    // MARK: - 把 Vision 结果转 FSM 输入

    @MainActor
    private func processFingerTips(_ tips: [FingerTip],
                                   frame: ARFrame,
                                   viewSize: CGSize,
                                   orientation: UIInterfaceOrientation,
                                   capturedAt: CFTimeInterval) {
        guard let layout = keyboardLayout,
              let arView = arView else { return }

        // 1. 把每个 tip 反投影到琴面所在水平面，得到世界坐标
        //    Vision 给的是图像坐标系（左下 0,0；右上 1,1）需要转屏幕坐标。
        var slots: [FingerObservation?] = Array(repeating: nil, count: 10)
        let displayT = frame.displayTransform(for: orientation, viewportSize: viewSize)

        for tip in tips {
            let slot = tip.slot
            guard slot >= 0 && slot < 10 else { continue }
            // Vision 坐标：x 向右，y 向上（左下为原点），0~1
            // 视图坐标：x 向右，y 向下（左上为原点）
            // displayTransform 已经处理了旋转，我们只要先把 y 翻转，再 apply。
            let imagePoint = CGPoint(x: tip.imagePoint.x,
                                     y: 1.0 - tip.imagePoint.y)
            let normalized = imagePoint.applying(displayT)
            let viewPoint = CGPoint(x: normalized.x * viewSize.width,
                                    y: normalized.y * viewSize.height)
            // 反投影到琴面平面
            guard let world = raycastToPlane(viewPoint: viewPoint, arView: arView) else {
                continue
            }
            let local = layout.worldToLocal(world)
            let midi = layout.midiAt(local: local)
            slots[slot] = FingerObservation(
                slot: slot,
                handedness: tip.handedness,
                fingerKind: tip.fingerKind,
                screenPoint: viewPoint,
                worldPoint: world,
                local: local,
                midi: midi,
                confidence: tip.confidence
            )
        }

        // 2. 喂给 FSM
        for slot in 0..<10 {
            updateFingerState(slot: slot, observation: slots[slot], at: capturedAt)
        }
        fingerObservations = slots
    }

    /// 单根手指的有限状态机推进
    @MainActor
    private func updateFingerState(slot: Int,
                                   observation: FingerObservation?,
                                   at now: CFTimeInterval) {
        var state = fingerStates[slot]

        // 没观测到这根手指 / 置信度太低 → 视为离开琴面
        guard let obs = observation, obs.confidence >= 0.4 else {
            handleLost(slot: slot, state: &state)
            fingerStates[slot] = state
            return
        }

        let height = obs.local.height
        let midi = obs.midi

        switch state.phase {
        case .idle:
            // 进入"按下候选"需要：在琴面上方、贴近接触阈值、有命中 MIDI
            if height < contactHeight, let midi = midi {
                state.pendingMIDI = midi
                state.pendingFrames += 1
                if state.pendingFrames >= pressConfirmFrames {
                    state.phase = .pressed
                    state.currentMIDI = midi
                    state.pendingMIDI = nil
                    state.pendingFrames = 0
                    state.lastPressAt = now
                    onPress?(midi, slot)
                }
            } else {
                state.pendingFrames = 0
                state.pendingMIDI = nil
            }

        case .pressed, .holding:
            // 离开判定：距离琴面 > releaseHeight → 松开
            if height > releaseHeight {
                if let oldMIDI = state.currentMIDI {
                    onRelease?(oldMIDI, slot)
                }
                state.currentMIDI = nil
                state.phase = .idle
                state.pendingFrames = 0
                state.pendingMIDI = nil
            } else if let newMIDI = midi, newMIDI != state.currentMIDI {
                // 手指还贴着琴面，但滑到了另一个键 → 先 release 旧的，立即 press 新的
                if let oldMIDI = state.currentMIDI {
                    onRelease?(oldMIDI, slot)
                }
                state.currentMIDI = newMIDI
                state.lastPressAt = now
                state.phase = .pressed
                onPress?(newMIDI, slot)
            } else if midi == state.currentMIDI {
                state.phase = .holding
            }
        }

        fingerStates[slot] = state
    }

    @MainActor
    private func handleLost(slot: Int, state: inout FingerState) {
        // 丢失观测时不立即 release——等下一次 ingest 再确认；
        // 但如果已经丢了 > 5 个 ingest 周期，则视为彻底松开。
        state.lostFrames += 1
        if state.lostFrames > 5 {
            if let midi = state.currentMIDI {
                onRelease?(midi, slot)
            }
            state.currentMIDI = nil
            state.phase = .idle
            state.pendingFrames = 0
            state.pendingMIDI = nil
            state.lostFrames = 0
        }
    }

    // MARK: - 反投影到琴面

    private func raycastToPlane(viewPoint: CGPoint, arView: ARView) -> SIMD3<Float>? {
        let results = arView.raycast(from: viewPoint,
                                     allowing: .existingPlaneGeometry,
                                     alignment: .horizontal)
        if let result = results.first {
            let t = result.worldTransform
            return SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        }
        return nil
    }

    // MARK: - Vision → FingerTip 提取

    private static func extractFingerTips(from observations: [VNHumanHandPoseObservation]) -> [FingerTip] {
        var tips: [FingerTip] = []
        for obs in observations {
            let handedness = Self.handedness(of: obs)
            // VNHumanHandPoseObservation 提供 5 个指尖关节点
            let mapping: [(FingerKind, VNHumanHandPoseObservation.JointName)] = [
                (.thumb,  .thumbTip),
                (.index,  .indexTip),
                (.middle, .middleTip),
                (.ring,   .ringTip),
                (.little, .littleTip),
            ]
            for (kind, joint) in mapping {
                guard let p = try? obs.recognizedPoint(joint), p.confidence >= 0.3 else { continue }
                tips.append(FingerTip(handedness: handedness,
                                      fingerKind: kind,
                                      imagePoint: CGPoint(x: p.location.x, y: p.location.y),
                                      confidence: Float(p.confidence)))
            }
        }
        return tips
    }

    private static func handedness(of obs: VNHumanHandPoseObservation) -> Handedness {
        switch obs.chirality {
        case .left:  return .left
        case .right: return .right
        case .unknown:
            return .right
        @unknown default:
            return .right
        }
    }

    private static func visionOrientation(for ui: UIInterfaceOrientation) -> CGImagePropertyOrientation {
        switch ui {
        case .portrait:           return .right
        case .portraitUpsideDown: return .left
        case .landscapeLeft:      return .down
        case .landscapeRight:     return .up
        case .unknown:            return .right
        @unknown default:         return .right
        }
    }
}

// MARK: - 数据类型

/// 一根手指本帧的观测结果
struct FingerObservation {
    /// 0..4 = 左手 拇/食/中/无名/小；5..9 = 右手
    let slot: Int
    let handedness: Handedness
    let fingerKind: FingerKind
    /// 屏幕坐标，HUD 画指尖点
    let screenPoint: CGPoint
    /// 世界坐标
    let worldPoint: SIMD3<Float>
    /// 琴面局部坐标
    let local: KeyboardLayout.LocalPoint
    /// 反查到的最近 MIDI（nil = 不在任何琴键上方）
    let midi: UInt8?
    let confidence: Float
}

enum Handedness { case left, right }
enum FingerKind: Int { case thumb = 0, index, middle, ring, little }

/// 单根手指的内部状态
private struct FingerState {
    enum Phase { case idle, pressed, holding }
    var phase: Phase = .idle
    /// 候选 MIDI（正在累计确认帧）
    var pendingMIDI: UInt8?
    var pendingFrames: Int = 0
    /// 当前已按住的 MIDI
    var currentMIDI: UInt8?
    var lastPressAt: CFTimeInterval = 0
    var lostFrames: Int = 0
}

/// Vision 出的原始指尖（图像坐标 0~1）
private struct FingerTip {
    let handedness: Handedness
    let fingerKind: FingerKind
    let imagePoint: CGPoint
    let confidence: Float

    /// 0..9 槽位
    var slot: Int {
        let base = handedness == .left ? 0 : 5
        return base + fingerKind.rawValue
    }
}
