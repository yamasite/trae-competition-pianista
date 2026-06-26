# Pianista · AR 真机模式 · 真手指 ↔ 真琴键 判定技术方案

> 适用范围：仅 AR Real 模式（`AppMode.arReal`）。
> AR Sim / Flat Sim 仍走"屏幕点击 / lane 模拟"的老路径，本方案不影响。
> MIDI 实物连接（`PracticeSession.midiConnected == true`）时，本方案自动让位给硬件 MIDI。

---

## 0. 现状 vs 目标

| 项目 | 现状（旧 arReal） | 目标（新 arReal） |
|------|------------------|------------------|
| 判定输入 | 屏幕上 5 个模拟按钮（`simulatedKeyboard`） | iPad 后置摄像头里"真手指 ↔ 真琴键" |
| 校准 | VLM 一次，拿到键盘四角 | 不变（同一套 `KeyboardLayout`） |
| 反馈 | `session.simulatePress(lane:)` 走 lane 抽象 | `session.pressLaneOn(_) / pressLaneOff(_)`，midi → lane 转换在 ARPianoView 内做 |
| 屏幕上"模拟琴键" | 始终显示（未连 MIDI 时） | 完全去掉，换成"指尖 + 命中键"可视化 |

---

## 1. 数据流（端到端）

```
ARSession (60fps)
  └─ ARFrame (CVPixelBuffer + cameraTransform + displayTransform)
      └─ FingerTracker.ingest(frame:viewSize:orientation:)   ← 抽帧 30→15fps
          ├─ Vision: VNDetectHumanHandPoseRequest
          │     → 每只手 × 5 指尖 (image 归一化坐标 + 置信度)
          ├─ image 归一化 → 视图坐标 (用 displayTransform)
          ├─ ARView.raycast(from:viewPoint, allowing:.existingPlaneGeometry, .horizontal)
          │     → 命中 worldPoint (SIMD3<Float>)
          ├─ KeyboardLayout.worldToLocal(worldPoint)
          │     → LocalPoint { lateral, depth, height }
          ├─ KeyboardLayout.midiAt(local:)
          │     → 可选 MIDI（按 lateral / depth 黑白键 zone 判断）
          └─ 10 指 FSM（idle ↔ pressed ↔ holding）
              ├─ height < 1.2cm 且置信度 OK → 触发 onPress(midi, slot)
              ├─ height > 2.2cm 或丢失 > 5 帧 → 触发 onRelease(midi, slot)
              └─ 还按着但 midi 变了 → 先 onRelease(旧) + onPress(新)（滑键）

onPress(midi, slot) → ARPianoView.Coordinator
  └─ if session.midiConnected { return }            // 硬件 MIDI 接管，跳过
  └─ if let lane = session.lanes.firstIndex(of: midi) { session.pressLaneOn(lane) }
  └─ else { session.playSoundOnly(midi:) }          // 不在 lane 里，只发声不计分

onRelease(midi, slot) → 同理转 pressLaneOff(lane)
```

---

## 2. 坐标系（关键基础）

`KeyboardLayout` 在 VLM 校准完成后已经在世界系里有 4 角，但旧实现只有"横向 lateral"一个轴。本方案补完 3 轴：

- **lateral**：沿白键宽度方向（C→D→...→B 递增），原点 = 最左白键左边缘
- **depth**：沿白键长度方向（玩家身侧 → 琴体内侧），原点 = 玩家身侧黑键根部所在的边
- **height**：垂直琴面向上，原点 = 琴面

```swift
var depthAxis: SIMD3<Float> {
    let up = SIMD3<Float>(planeTransform.columns.1.x, ..., ...)
    let axis = simd_cross(up, lateralAxis)   // 右手系叉乘
    return normalize(axis)
}

func worldToLocal(_ p: SIMD3<Float>) -> LocalPoint {
    let rel = p - origin
    return LocalPoint(
        lateral: dot(rel, lateralAxis),
        depth:   dot(rel, depthAxis),
        height:  dot(rel, upAxis)
    )
}
```

经验常数（公版 88 键电子琴均值）：
- 白键长度 ≈ **14 cm**
- 黑键长度 ≈ **9 cm**（从玩家身侧黑键根部开始）

由此，**黑键 zone** = `depth ∈ [0.018, 0.094] m`（取黑键长度 ×20% 容差），落在 zone 外的命中一律按白键判定。

---

## 3. 指尖 FSM（每指独立）

10 个 slot：`(.left, .thumb..pinky) ∪ (.right, .thumb..pinky)`。

```
idle
 │  height ≤ 1.2cm 且连续 2 帧命中同一 MIDI
 ▼
pressed   ── onPress(midi, slot)
 │  height ∈ (1.2cm, 2.2cm)
 ▼
holding   ── 滑键时切 midi
 │
 ├─ height > 2.2cm                     → idle, onRelease(midi)
 ├─ 视觉丢失 > 5 帧 (≈0.33s @15fps)    → idle, onRelease(midi)
 └─ 新命中 midi' ≠ midi                → onRelease(midi) + onPress(midi')
```

调参常量（`FingerTracker` 顶部，便于现场 tune）：
```swift
let contactHeight: Float = 0.012        // 接触阈值（米）
let releaseHeight: Float = 0.022        // 释放阈值（米，迟滞）
let pressConfirmFrames = 2              // 抑制抖动
let lostFrameTolerance = 5              // 允许丢失帧数
let frameStride = 2                     // 30fps → 15fps
let minConfidence: Float = 0.4          // Vision 关节置信度
```

迟滞设计避免在阈值附近抖动反复触发。

---

## 4. Vision 管线（异步 + 节流）

```swift
private let visionQueue = DispatchQueue(label: "pianista.vision", qos: .userInteractive)
private var visionInFlight = false       // 防堆积
private var frameCounter = 0

func ingest(frame: ARFrame, viewSize: CGSize, orientation: UIInterfaceOrientation) {
    frameCounter += 1
    guard frameCounter % frameStride == 0 else { return }   // 抽帧
    guard !visionInFlight else { return }                   // 上一帧没处理完就丢
    visionInFlight = true

    let pixelBuffer = frame.capturedImage
    let displayT = frame.displayTransform(for: orientation, viewportSize: viewSize)
    let cgOrientation = orientation.cgImageOrientation

    visionQueue.async { [weak self] in
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer,
                                            orientation: cgOrientation,
                                            options: [:])
        try? handler.perform([request])
        let observations = request.results ?? []
        Task { @MainActor [weak self] in
            self?.process(observations: observations, displayT: displayT, viewSize: viewSize)
            self?.visionInFlight = false
        }
    }
}
```

Vision → 视图坐标转换（Vision 是左下原点，UIKit 是左上原点）：
```swift
let imagePoint = CGPoint(x: tip.x, y: 1.0 - tip.y)        // 翻 y
let normalized = imagePoint.applying(displayT)            // ARKit 自带画幅校正
let viewPoint = CGPoint(x: normalized.x * viewSize.width,
                        y: normalized.y * viewSize.height)
```

视图坐标 → 3D 世界：
```swift
let results = arView.raycast(from: viewPoint,
                             allowing: .existingPlaneGeometry,
                             alignment: .horizontal)
guard let hit = results.first else { return nil }
let world = SIMD3<Float>(hit.worldTransform.columns.3.x, .y, .z)
```

`existingPlaneGeometry`（而非 `estimatedPlane`）保证只命中 ARKit 已经确认的琴面平面，杜绝把桌面/书页当琴面。

---

## 5. 真机模式 HUD 改造

去掉：
- `HUDOverlay.simulatedKeyboard`（5 个圆按钮）
- `footerBar` 里"MIDI 未连接 · 屏幕模拟"提示
- L36-38 的渲染条件

加入：
- `FingerTipsOverlay` —— 直接消费 `FingerTracker.fingerObservations`，画 10 个小圆点（按下时变色 + 显示 MIDI label）
- footerBar 改为"摄像头识别中" + 当前帧检测到的指数
- 当 `session.midiConnected == true` 时，HUD 不渲染指尖（让位给硬件 MIDI）

---

## 6. 风险与兜底

| 风险 | 兜底 |
|------|------|
| Vision 漏检（光线弱、手离镜头远） | FSM `lostFrameTolerance = 5`，短暂丢失视为还按着 |
| Raycast 没命中（手指在琴面外） | LocalPoint.height 用平面距离近似（备用通道） |
| 多指落同一键 | 同 slot 才允许 release，不同 slot 重复 press 合流 |
| 滑键（glissando） | 检测到 midi 变化 → 自动 release+press |
| 抖动 | `pressConfirmFrames = 2` + 迟滞 + 置信度门 |
| 性能 | 抽帧到 15fps + `visionInFlight` 单飞 |
| 真接了 MIDI | `midiConnected` 直接 short-circuit，FingerTracker 仍 publish 指尖（HUD 可不画） |
| 校准失败 | `KeyboardLayout` 不存在时 `ingest` 直接 return |

---

## 7. 落地阶段（已与用户对齐）

用户拍板："完整四阶段一次到位" + "模拟键盘完全去掉"。

| 阶段 | 内容 | 状态 |
|------|------|------|
| 1. 局部坐标系 | `KeyboardLayout.LocalPoint` / `depthAxis` / `worldToLocal` / `midiAt(local:)` | ✅ 已完成（[Calibration.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Calibration.swift)） |
| 2. FingerTracker 核心 | Vision 异步管线 + 10 指 FSM + 滑键 | ✅ 已完成（[FingerTracker.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/FingerTracker.swift)） |
| 3. ARPianoView 接入 | `bind/updateLayout/ingest` + `onPress/onRelease` → `session.press*` | 🚧 进行中 |
| 4. HUD 改造 | 删 `simulatedKeyboard`，加 `FingerTipsOverlay` | ⏳ 待做 |
| 5. 编译验证 | `xcodebuild build` Pianista scheme | ⏳ 待做 |

---

## 8. 关键文件锚点

- 局部坐标系：[Calibration.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Calibration.swift) `KeyboardLayout.LocalPoint / midiAt(local:)`
- 指尖跟踪：[FingerTracker.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/FingerTracker.swift)
- AR 接入：[ARPianoView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ARPianoView.swift) `Coordinator.attach / applyCalibration / session(_:didUpdate frame:)`
- HUD 可视化：[HUDOverlay.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/HUDOverlay.swift) `simulatedKeyboard`（待删）+ `FingerTipsOverlay`（待加）
- 上下游 API：[PracticeSession.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/PracticeSession.swift) `pressLaneOn / pressLaneOff / midiConnected / lanes / playSoundOnly`
