import Foundation
import UIKit
import simd

/// 校准结果：一次 VLM 推理给出的、关于真实钢琴的几何理解。
struct KeyboardLayout {
    /// 最左白键的左边缘在世界中的位置
    let leftEdgeWorld: SIMD3<Float>
    /// 最右白键的右边缘在世界中的位置
    let rightEdgeWorld: SIMD3<Float>
    /// 中央 C（MIDI 60）的世界位置；若 VLM 无法识别则为 nil（fallback 用中点)
    let centerCWorld: SIMD3<Float>?
    /// C5（MIDI 72，比中央 C 高一个八度）的世界位置。
    /// 若 VLM 能给出，pitch 就用 (C5-C4)/7 精算——比 (width/whiteKeyCount) 稳得多。
    let octaveUpCWorld: SIMD3<Float>?
    /// 可见白键数量
    let whiteKeyCount: Int
    /// 键盘前后边的间距（米）——从 4 角推出的"白键长度"实测值。
    /// 用来让 lane 视觉长度跟着琴实际尺寸走（标准 14cm、迷你 7cm、玩具 5cm 都能贴合）。
    let keyboardDepth: Float
    /// 琴面所在平面的世界变换（用于后续把音符锚到正确高度）
    let planeTransform: simd_float4x4

    /// 单个白键的世界宽度（米）。优先用 C4↔C5 的实测距离 / 7 个白键间隔，
    /// 否则退回 整体宽度 / whiteKeyCount（VLM 数白键容易错 ±1）。
    var whiteKeyPitch: Float {
        if let c4 = centerCWorld, let c5 = octaveUpCWorld {
            // 沿琴键左右方向投影：避免 VLM 给的两个 C 在深度方向有抖动
            let projected = abs(simd_dot(c5 - c4, lateralAxisFromEdges))
            if projected > 0.02 {  // 至少 2cm，过滤掉 VLM 两个点重叠的退化情况
                return projected / 7.0
            }
        }
        let total = simd_distance(leftEdgeWorld, rightEdgeWorld)
        return total / Float(max(whiteKeyCount, 1))
    }

    /// 键盘沿"长边"的单位方向向量（左 → 右）。
    /// 优先用 C4→C5 这条"两黑键组之间"的方向——比四角连线更稳（VLM 找黑键组比找键盘外框靠谱）。
    /// 只在 C4/C5 之一缺失时退回 leftEdge→rightEdge。
    var lateralAxis: SIMD3<Float> {
        if let c4 = centerCWorld, let c5 = octaveUpCWorld {
            let v = c5 - c4
            let len = simd_length(v)
            if len > 0.02 { return v / len }
        }
        return lateralAxisFromEdges
    }

    /// 单纯从四角推出的左右方向——给 pitch 计算和 lateralAxis 自身做兜底用。
    private var lateralAxisFromEdges: SIMD3<Float> {
        let v = rightEdgeWorld - leftEdgeWorld
        let len = simd_length(v)
        return len > 0 ? v / len : SIMD3<Float>(1, 0, 0)
    }

    /// 给定一个 MIDI 音高（白键或黑键），返回它在世界中的中心位置。
    /// 黑键定位为相邻两白键中点 + 沿琴键短边方向略微后退（更接近真实琴键的黑键位置）
    func worldPosition(forWhiteKey midi: UInt8) -> SIMD3<Float> {
        worldPosition(for: midi)
    }

    /// 实际外推：支持白键 + 黑键
    func worldPosition(for midi: UInt8) -> SIMD3<Float> {
        let anchorMIDI: UInt8 = 60
        let anchorWorld: SIMD3<Float>
        if let c = centerCWorld {
            anchorWorld = c
        } else {
            anchorWorld = (leftEdgeWorld + rightEdgeWorld) * 0.5
        }

        if Self.isBlackKey(midi) {
            // 黑键 = 它两侧白键的中点
            let leftWhite = Self.nearestWhiteKey(below: midi)
            let rightWhite = Self.nearestWhiteKey(above: midi)
            let leftSteps = Self.whiteKeySteps(from: anchorMIDI, to: leftWhite)
            let rightSteps = Self.whiteKeySteps(from: anchorMIDI, to: rightWhite)
            let leftPos = anchorWorld + lateralAxis * (Float(leftSteps) * whiteKeyPitch)
            let rightPos = anchorWorld + lateralAxis * (Float(rightSteps) * whiteKeyPitch)
            return (leftPos + rightPos) * 0.5
        }

        let deltaSteps = Self.whiteKeySteps(from: anchorMIDI, to: midi)
        return anchorWorld + lateralAxis * (Float(deltaSteps) * whiteKeyPitch)
    }

    private static func isBlackKey(_ midi: UInt8) -> Bool {
        let pc = Int(midi) % 12
        return [1, 3, 6, 8, 10].contains(pc) // C# D# F# G# A#
    }

    private static func nearestWhiteKey(below midi: UInt8) -> UInt8 {
        var m = midi
        while isBlackKey(m) && m > 0 { m -= 1 }
        return m
    }

    private static func nearestWhiteKey(above midi: UInt8) -> UInt8 {
        var m = midi
        while isBlackKey(m) && m < 127 { m += 1 }
        return m
    }

    /// 两个白键之间的白键步数（按钢琴白键索引计算，跳过黑键）
    static func whiteKeySteps(from a: UInt8, to b: UInt8) -> Int {
        whiteKeyIndex(b) - whiteKeyIndex(a)
    }

    /// MIDI 音高 → 全键盘白键索引（C-1 = 0, D-1 = 1, ...），黑键归到上一个白键
    private static func whiteKeyIndex(_ midi: UInt8) -> Int {
        let octave = Int(midi) / 12
        let pitchClass = Int(midi) % 12
        // C D E F G A B 在八度内的白键索引：0 1 2 3 4 5 6
        let map: [Int] = [0, 0, 1, 1, 2, 3, 3, 4, 4, 5, 5, 6]
        return octave * 7 + map[pitchClass]
    }

    // MARK: - 真机模式：世界点 ↔ 琴面局部坐标

    /// 琴面局部坐标系（用于把指尖 3D 点反查 MIDI）：
    ///   - lateral：沿白键宽度方向（左→右），原点 = 最左白键左边缘
    ///   - depth：  沿白键长度方向（玩家身侧→琴体内侧），原点 = 白键前沿
    ///   - height： 离琴面的垂直距离（上方为正），原点 = 琴面所在平面 y 值
    /// `height` 用于按下/松开检测；`lateral / depth` 用于反查到底按的是哪个键。
    struct LocalPoint {
        let lateral: Float
        let depth: Float
        let height: Float
    }

    /// 估算的白键深度（玩家身侧到琴体内侧的长度），用于做"白键 vs 黑键"区分。
    /// 常见 61/76 键电子琴白键长度 ≈ 14cm，黑键长度 ≈ 9cm，所以黑键集中在 [0.06, 0.14] 区段。
    static let estimatedWhiteKeyDepthMeters: Float = 0.14
    static let estimatedBlackKeyDepthMeters: Float = 0.09

    /// 沿琴体内侧方向的单位向量。
    /// 我们没有"琴体方向"的直接观测，但 `planeTransform.columns.2`（z 轴）在 ARKit
    /// 的水平面里是平面法线之外的"任意切方向"——更稳的做法是用平面法线（y_world，
    /// 即琴面**向上**方向）和 `lateralAxis` 叉乘得到"在琴面内、与 lateralAxis 垂直"的方向。
    var depthAxis: SIMD3<Float> {
        // 平面法线（向上）= world y 轴在平面 transform 里通常就是 (0,1,0)。
        // 用 planeTransform 的 y 列更稳妥（旋转/倾斜后也成立）。
        let up = SIMD3<Float>(planeTransform.columns.1.x,
                              planeTransform.columns.1.y,
                              planeTransform.columns.1.z)
        let axis = simd_cross(up, lateralAxis)
        let len = simd_length(axis)
        return len > 0 ? axis / len : SIMD3<Float>(0, 0, 1)
    }

    /// 把世界坐标转换到琴面局部系。
    /// - 反查 MIDI 用 (lateral, depth)
    /// - 按下检测用 height（指尖在琴面上方多高）
    func worldToLocal(_ p: SIMD3<Float>) -> LocalPoint {
        let origin = leftEdgeWorld
        let delta = p - origin
        let lateral = simd_dot(delta, lateralAxis)
        let depth = simd_dot(delta, depthAxis)
        // 琴面法线 = 平面 y 轴（向上）
        let up = SIMD3<Float>(planeTransform.columns.1.x,
                              planeTransform.columns.1.y,
                              planeTransform.columns.1.z)
        let upNorm = simd_length(up) > 0 ? up / simd_length(up) : SIMD3<Float>(0, 1, 0)
        // 平面"高度" = origin 沿 up 投影
        let originHeight = simd_dot(origin, upNorm)
        let height = simd_dot(p, upNorm) - originHeight
        return LocalPoint(lateral: lateral, depth: depth, height: height)
    }

    /// 用 (lateral, depth) 反查最贴近的 MIDI。
    /// - 玩家手指落在白键的"前段"（depth < blackKeyDepth）→ 一定是白键
    /// - 落在"后段"（黑键区间，depth ∈ [blackKeyDepth*0.2, blackKeyDepth]）+ 横向 x 接近某黑键中线 → 黑键
    /// - 落在白键后段但横向远离任何黑键中线 → 仍判作白键（黑键之间的白键尾段）
    /// 横向命中半径：白键宽 * 0.55，黑键宽 * 0.55（黑键宽 ≈ 0.6 × 白键宽）。
    /// 返回 nil = 远离任何琴键（落在键盘外）。
    func midiAt(local: LocalPoint, midiRange: ClosedRange<UInt8> = 21...108) -> UInt8? {
        // 1. 横向超过键盘范围 → 不命中
        let totalLateral = whiteKeyPitch * Float(max(whiteKeyCount, 1))
        guard local.lateral > -whiteKeyPitch * 0.3,
              local.lateral < totalLateral + whiteKeyPitch * 0.3 else {
            return nil
        }
        // 2. 离琴面过远（>5cm）或在琴面下方（<-2cm，明显是穿透）→ 不命中
        guard local.height > -0.02, local.height < 0.05 else { return nil }

        // 3. 黑键深度优先：先看是不是落在黑键纵向范围里
        let isInBlackZone = local.depth >= Self.estimatedBlackKeyDepthMeters * 0.2
                          && local.depth <= Self.estimatedBlackKeyDepthMeters * 1.05

        if isInBlackZone,
           let blackMidi = nearestBlackKey(toLateral: local.lateral, midiRange: midiRange) {
            return blackMidi
        }

        // 4. 否则判作白键（按 lateral 落在第几个白键）
        return nearestWhiteKey(toLateral: local.lateral, midiRange: midiRange)
    }

    /// 给定横向距离，找最近的黑键 MIDI（命中半径 = 黑键宽 × 0.55）
    private func nearestBlackKey(toLateral lateral: Float,
                                 midiRange: ClosedRange<UInt8>) -> UInt8? {
        let blackWidth = whiteKeyPitch * 0.6
        let limit = blackWidth * 0.55
        var bestMidi: UInt8?
        var bestDist: Float = .infinity
        for midi in midiRange where Self.isBlackKey(midi) {
            let center = lateralForMIDI(midi)
            let d = abs(center - lateral)
            if d < bestDist {
                bestDist = d
                bestMidi = midi
            }
        }
        return bestDist <= limit ? bestMidi : nil
    }

    /// 给定横向距离，找最近的白键 MIDI
    private func nearestWhiteKey(toLateral lateral: Float,
                                 midiRange: ClosedRange<UInt8>) -> UInt8? {
        var bestMidi: UInt8?
        var bestDist: Float = .infinity
        for midi in midiRange where !Self.isBlackKey(midi) {
            let center = lateralForMIDI(midi)
            let d = abs(center - lateral)
            if d < bestDist {
                bestDist = d
                bestMidi = midi
            }
        }
        return bestDist <= whiteKeyPitch * 0.55 ? bestMidi : nil
    }

    /// 给定一个 MIDI（白键或黑键），返回它在琴面局部 lateral 轴上的中心位置。
    /// 与 `worldPosition(for:)` 对应，但只算 lateral 一维。
    private func lateralForMIDI(_ midi: UInt8) -> Float {
        let anchorMIDI: UInt8 = 60
        // anchor 在 lateral 上的位置
        let anchorWorld: SIMD3<Float> = centerCWorld ?? (leftEdgeWorld + rightEdgeWorld) * 0.5
        let anchorLateral = simd_dot(anchorWorld - leftEdgeWorld, lateralAxis)

        if Self.isBlackKey(midi) {
            let leftWhite = Self.nearestWhiteKey(below: midi)
            let rightWhite = Self.nearestWhiteKey(above: midi)
            let leftSteps = Self.whiteKeySteps(from: anchorMIDI, to: leftWhite)
            let rightSteps = Self.whiteKeySteps(from: anchorMIDI, to: rightWhite)
            let left = anchorLateral + Float(leftSteps) * whiteKeyPitch
            let right = anchorLateral + Float(rightSteps) * whiteKeyPitch
            return (left + right) * 0.5
        }
        let steps = Self.whiteKeySteps(from: anchorMIDI, to: midi)
        return anchorLateral + Float(steps) * whiteKeyPitch
    }
}

/// 当前校准流程所处的阶段，驱动 UI 显示。
@MainActor
final class CalibrationState: ObservableObject {
    enum Phase: Equatable {
        case searchingPlane
        case planeReady
        case capturing
        case ready
        case failed(String)
    }

    @Published var phase: Phase = .searchingPlane
    @Published var capturedImage: UIImage?
    @Published private(set) var layout: KeyboardLayout?
    /// 校准完成时间戳；用于 UI 显示"对齐已 X 分钟前"
    @Published private(set) var lastReadyAt: Date?

    func reset() {
        phase = .searchingPlane
        capturedImage = nil
        layout = nil
        lastReadyAt = nil
    }

    /// 从 `.ready` 回到 `.planeReady` 以触发再次校准——保留旧 layout 直到新结果到来，避免画面"突然空一下"
    func requestRecalibration() {
        phase = .planeReady
    }

    func markPlaneReady() {
        if case .searchingPlane = phase { phase = .planeReady }
    }

    func beginCapture(snapshot: UIImage) {
        capturedImage = snapshot
        phase = .capturing
    }

    func finishCapture(layout: KeyboardLayout) {
        self.layout = layout
        phase = .ready
        lastReadyAt = Date()
    }

    func failCapture(reason: String) {
        phase = .failed(reason)
    }
}

// MARK: - AR 模拟模式下的"3D 钢琴 ↔ 2D 屏幕"对齐表

/// 高频投影坐标（30fps 全字典写入），单独成一个 ObservableObject。
/// 拆出来的目的：让 ARSimChrome、Sim3DBackgroundView 等**只关心低频信号**的
/// 视图不再被每帧投影刷新触发重建。
/// 只有真正需要每帧重画的视图（下落色块、判定线、命中光斑、命中检测）才订阅这个对象。
@MainActor
final class ARSimProjection: ObservableObject {
    /// MIDI → 屏幕坐标（全屏坐标系，与 SimulatorView GeometryReader 对齐）。
    /// 琴键的**前沿点**——最靠近相机的那条边，也是判定线所在。
    @Published var screenCenters: [UInt8: CGPoint] = [:]
    /// MIDI → 琴键**远端点**的屏幕坐标——靠琴体那一侧。
    @Published var keyFarPoints: [UInt8: CGPoint] = [:]
    /// 白键顶面 y（屏幕坐标；越小越高）——下落区底 / 判定线
    @Published var whiteKeyTopY: CGFloat = 0
    /// 白键底面 y
    @Published var whiteKeyBottomY: CGFloat = 0
    /// 投影出的单个白键平均屏幕宽度
    @Published var whiteKeyScreenWidth: CGFloat = 30

    func update(centers: [UInt8: CGPoint],
                farPoints: [UInt8: CGPoint],
                top: CGFloat, bottom: CGFloat,
                whiteW: CGFloat) {
        self.screenCenters = centers
        self.keyFarPoints = farPoints
        self.whiteKeyTopY = top
        self.whiteKeyBottomY = bottom
        self.whiteKeyScreenWidth = whiteW
    }
}

/// AR 模拟下的低频对齐状态。
/// 触摸按键 / VLM 校准 / ARView 尺寸——都是少数事件触发的变化，
/// 跟 30fps 投影刷新解耦：订阅这个对象的视图只在真正的状态切换时重建。
@MainActor
final class ARSimAlignment: ObservableObject {
    /// 30fps 投影坐标。需要每帧重画的视图用 `@ObservedObject` 单独订阅 projection；
    /// 通过 alignment.projection 读取本身不会订阅。
    let projection = ARSimProjection()

    /// 当前在被玩家按下的 MIDI 集合——Coordinator 每帧读这个让 3D 琴键下沉
    @Published var pressedMIDIs: Set<UInt8> = []

    /// VLM 校准的四角屏幕坐标（顺时针顺序）——nil = 未运行
    @Published var vlmCornersScreen: [CGPoint]?
    @Published var vlmStatus: String?
    @Published var vlmRunning: Bool = false

    /// Sim3DBackgroundView.Coordinator 注入：抓取当前 ARView 的快照供 VLM 用
    var captureSnapshot: ((@escaping (UIImage?) -> Void) -> Void)?
    /// 当前 ARView 的尺寸——所有 2D 叠加层（命中、判定线、下落色块）的 frame 来源。
    /// 与 screenCenters 同源（都来自 arView.bounds），这样首次 layout、旋转、
    /// sheet 弹出等任何 bounds 变化时，叠加层尺寸和琴键投影坐标一定同步。
    /// 只在尺寸真正变化时 publish，避免 30fps 全树重渲染。
    @Published private(set) var viewSize: CGSize = .zero

    func updateProjections(centers: [UInt8: CGPoint],
                           farPoints: [UInt8: CGPoint],
                           top: CGFloat, bottom: CGFloat,
                           whiteW: CGFloat, viewSize: CGSize) {
        // 高频字段直接写入子对象——只有 projection 订阅者收到通知，
        // alignment 自己的 objectWillChange **不会**被这次写入触发。
        projection.update(centers: centers,
                          farPoints: farPoints,
                          top: top, bottom: bottom,
                          whiteW: whiteW)
        if self.viewSize != viewSize {
            self.viewSize = viewSize
        }
    }
}
