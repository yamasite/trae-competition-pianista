# Pianista 技术架构 Spec

> 用 XR + 多模态大模型让孩子自主学钢琴的 iPad Demo。
> 本文是整个 App 的**权威技术架构说明**，后续所有迭代以此为基准。
> 代码位置：`demo/Pianista/Sources/`，构建配置 `demo/project.yml`（xcodegen）。

---

## 0. 文档约定

- **MIDI**：标准 MIDI 音高编号，中央 C = 60。
- **拍（beat）**：谱面时间的基本单位，与 BPM 解耦。`秒 = 拍 × 60 / bpm`。
- **lane（轨道）**：当前曲目用到的一组 MIDI，定义了下落色块和引导带的列。
- **slot（手指槽）**：0..4 = 左手拇/食/中/无名/小，5..9 = 右手。共 10 槽。
- 所有 `@MainActor` 标注的类型只在主线程访问；Vision 推理在独立 `userInitiated` 队列。

---

## 1. 总体架构

### 1.1 三种运行模式（AppMode）

App 用同一套谱面 / 判定 / 计分内核（`PracticeSession`），在三种"外壳"下渲染与采集输入：

| 模式 | enum | 输入来源 | 渲染 | 设备要求 | 用途 |
|------|------|----------|------|----------|------|
| 平面模拟 | `.flatSim` | 屏幕触摸 | 纯 2D 深色背景 + 钢琴 | 零（任意模拟器） | 最快验证玩法 / 谱面 |
| AR 模拟 | `.arSim` | 屏幕触摸 | RealityKit `.nonAR` 3D 房间 + 钢琴 | 无需摄像头 | 桌面上演示"伪 AR"观感 |
| AR 真机 | `.arReal` | 摄像头识别真手指 / MIDI 硬件 | ARKit 实景 + RealityKit 叠加 | iPad + ARKit + 摄像头 | 真琴真机最终形态 |

模式由 `ContentView` 的 `@State mode: AppMode` 持有，欢迎页选择后进入。
定义见 [ContentView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ContentView.swift#L13-L21)。

### 1.2 两个阶段（AppStage）

- `.welcome`：[WelcomeView](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/WelcomeView.swift) — 选模式（3 卡）+ 选曲（按难度分组）+ 开始。
- `.practicing`：`practicingLayer` — 按 `mode` switch 出 AR/模拟视图 + `HUDOverlay`。

切换由 `startPractice()` / `backToWelcome()` 驱动，见 [ContentView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ContentView.swift#L170-L184)。

### 1.3 顶层依赖注入图

`ContentView` 是所有共享状态的 owner（`@StateObject`），向下注入：

```
ContentView
├── PracticeSession      谱面/判定/计分/时钟/音频（所有模式共享的内核）
├── CalibrationState     AR 真机校准 FSM（仅 .arReal 用）
├── ARBridge             SwiftUI 按钮 → ARPianoView.Coordinator 的桥
├── SongStore            曲库（扫描 bundle MIDI → Song）
├── ARSimAlignment       AR 模拟下 3D 钢琴 ↔ 屏幕投影（含子对象 projection）
├── FingerTracker        真手指识别 → 琴键判定（仅 .arReal 用）
└── (DEBUG) SimulatedFingerDriver  模拟数据流驱动，验证 FingerTracker FSM
        │
        ├─ .arReal  → ARPianoView(session, calibration, fingerTracker, calibrator, bridge)
        ├─ .arSim   → SimulatorView(session, backdrop:.ar3D, alignment, calibrator)
        ├─ .flatSim → SimulatorView(session, backdrop:.flat, alignment)
        └─ 全模式  → HUDOverlay(session, calibration, songStore, fingerTracker, mode, …)
```

`calibrator` 是 `OpenAICompatibleCalibrator`（火山方舟 Ark + 豆包视觉），通过环境变量
`PIANISTA_VLM_KEY`（必填）/ `PIANISTA_VLM_MODEL`（可选）注入。见 [ContentView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ContentView.swift#L44-L48)。

---

## 2. 核心内核：PracticeSession

[PracticeSession.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/PracticeSession.swift) 是三模式共享的**唯一真相源**。`@MainActor final class … ObservableObject`。

### 2.1 时钟模型

- 统一时钟基准 `CACurrentMediaTime()`；`startMediaTime` 为曲首锚点。
- `CADisplayLink`（经 `DisplayLinkProxy`）每帧调用 `tick()`，更新 `elapsed` / `currentBeat`。
- `clockRunning` 控制时钟是否推进；暂停时把 `elapsed` 存入 `pausedAtElapsed`，恢复时回算 `startMediaTime`。
- 时钟生命周期 API：
  - `start()`：重置统计、装载谱面、起 DisplayLink、起 MIDI / 节拍器 / 合成器（**不自动开播**）。
  - `startChartClock()`：开始/继续谱面时钟（曲已结束则从头）。
  - `pauseChartClock()`：暂停并记忆进度。
  - `resetProgress()`：清零进度与统计、重载 notes（不卸载 DisplayLink / MIDI）。
  - `stop()`：卸载 DisplayLink / MIDI / 音频。

谁来开播：
- 模拟模式（flat/arSim）：`HUDOverlay` 的"玩法引导 → 我知道了 → 3 秒倒计时"结束后 `startChartClock()`。
- AR 真机：`ContentView.onChange(calibration.phase == .ready)` 触发 `startChartClock()`，其他相位 `pauseChartClock()`。见 [ContentView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ContentView.swift#L146-L165)。

### 2.2 谱面与节奏参数

| 字段 | 含义 | 默认 |
|------|------|------|
| `bpm` | 每分钟拍数 | 随曲目 |
| `timeSignature` | 拍号 | 4/4 |
| `lanes: [UInt8]` | 当前曲目用到的 MIDI 列 | 随曲目 |
| `leadInBeats` | 起始静默 | 2 拍 |
| `noteFallBeats` | 色块从顶端落到判定线 | 4 拍 |
| `perfectWindow` | Perfect 判定半窗 | 0.08s |
| `goodWindow` | Good 判定半窗 | 0.18s |
| `holdMinimumRatio` | 长音最小持续比例 | 0.6 |

派生：`secondsPerBeat = 60/bpm`，`noteFallDuration = noteFallBeats × secondsPerBeat`。

### 2.3 判定与计分（核心规则）

入口统一为 `handleHit(KeyHit)`，`KeyHit = (midi, timestamp, isOn)`。

**Note On**（`handleNoteOn`）：
1. 在未判定、同 MIDI 的音符里取**时间最近**的候选。
2. `delta = |目标秒 − 实际秒|`，`delta > goodWindow` → 忽略（不判定）。
3. `delta ≤ perfectWindow` → Perfect；否则 Good。
4. 记录 `heldFrom`（开始长音持续判定）。
5. 计分：Perfect `+300 + min(combo,50)×4`；Good `+150 + min(combo,50)×2`。连击累加，`maxCombo` 更新。

**Note Off**（`handleNoteOff` → `finalizeHold`）：
- 找当前正按住、同 MIDI 的音符，结算 `actual/target` 比例。
- `ratio < 0.6` → `tooShort`，且**把 Perfect 降级为 Good**（扣回 perfectCount，加 goodCount）。
- 否则 `held`。

**超时与收尾**（`tick()` 内每帧）：
- 未判定音符 `dt > goodWindow` → `miss`，连击归零。
- 已按住未松开且超过目标时值 + 0.4s → 自动判 `held`。
- 全部判定完且超过最后一音 + 1.5s → `finishSong()`（置 `isFinished`）。

### 2.4 输入入口（按模式区分）

| API | 来源 | 行为 |
|-----|------|------|
| `pressLaneOn(lane)` / `pressLaneOff(lane)` | 模拟模式触摸、AR 真机手指命中 lane | 真实按住/释放，参与判定 |
| `simulatePress(lane)` | 屏幕模拟键（一次性点击） | 自动 on→（按目标时值后）off |
| `playSoundOnly(midi)` | AR 真机手指命中非 lane 键 | 只发声，不判定 |
| MIDI 硬件 | `MIDIInput` 回调 | 走 `handleHit`，`midiConnected=true` 时**禁用视觉判定** |

### 2.5 派生数据

- `visibleNotes() -> [(note, progress, lane, lengthRatio)]`：给 AR/HUD 渲染下落色块用。`progress` ∈ 0..1 表示落地进度，`lengthRatio` 表示长音视觉长度。
- `beatInMeasure`：小节内拍位，给节拍指示器用。

---

## 3. AR 真机管线（.arReal）

入口视图 [ARPianoView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ARPianoView.swift)（`UIViewRepresentable` → `ARView`），核心逻辑在 `@MainActor Coordinator: NSObject, ARSessionDelegate`。

### 3.1 校准管线（VLM 一次推理 → KeyboardLayout）

```
ARWorldTrackingConfiguration(.horizontal planeDetection)
   │ session(didAdd:) 选最大水平面 → CalibrationState.markPlaneReady()  [.planeReady]
   │ 用户点 "AI 识别琴键"（HUDOverlay 按钮 → ARBridge.requestCapture）
   ▼
requestCapture()  [.capturing]
   │ 抓 currentFrame.capturedImage → UIImage
   ▼
calibrator.detectKeyboard(in:) ── 异步 ──▶ 火山方舟 Ark / 豆包视觉
   │ 返回 VLMKeyboardObservation { corners[4]（左上→右上→右下→左下）, centerC?, whiteKeyCount }
   ▼
applyCalibration():
   │ 4 角归一化坐标 → unproject() 反投影到平面 → 4 个世界点
   │ leftEdge = (topLeft+bottomLeft)/2,  rightEdge = (topRight+bottomRight)/2  （取中点抗角点漂移）
   │ centerC → 世界点（可选）
   ▼
KeyboardLayout { leftEdgeWorld, rightEdgeWorld, centerCWorld?, whiteKeyCount, planeTransform }
   │ installLanes(layout)  → RealityKit 引导带
   │ CalibrationState.finishCapture(layout)  [.ready]  → 触发 startChartClock()
   └ fingerTracker.updateLayout(layout, plane)  → 启用手指识别
```

校准状态机见 [CalibrationState](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Calibration.swift#L231-L277)：
`.searchingPlane → .planeReady → .capturing → .ready / .failed(reason)`。
`requestRecalibration()` 回到 `.planeReady` 但保留旧 layout，避免画面闪空。

**反投影 `unproject()`**（[ARPianoView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ARPianoView.swift#L378-L435)）：
优先 `ARView.raycast(allowing:.existingPlaneGeometry, alignment:.horizontal)`；失败 fallback 到
`rayPlaneIntersection`（用相机 `intrinsics` 构造射线与平面 y 求交）。

**VLM 协议**（[VisionCalibrator.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/VisionCalibrator.swift)）：
- `protocol VisionCalibrator: Sendable { detectKeyboard(in:) async throws -> VLMKeyboardObservation }`，可换厂商。
- `OpenAICompatibleCalibrator`：downscale 到 1024 + jpeg 0.75 + base64 data URL，OpenAI 兼容 `chat/completions`，强约束 JSON schema（`found/corners/white_key_count/middle_c`），`temperature=0`，超时 20s。
- 解析容错：剥离 ```` ``` ```` 代码块、`whiteKeyCount` 缺省 14。

### 3.2 KeyboardLayout 几何（局部坐标系）

[KeyboardLayout](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Calibration.swift#L6-L228)：把世界坐标与琴键 MIDI 互相换算。

- **三轴局部系**（`LocalPoint`）：
  - `lateral`：沿白键宽度（左→右），原点 = 最左白键左边缘。
  - `depth`：沿白键长度（玩家身侧→琴体内侧），由平面法线 × lateral 叉乘得到。
  - `height`：离琴面垂直距离（用于按下检测）。
- `worldToLocal(world) -> LocalPoint`。
- `midiAt(local:) -> UInt8?`：
  - 横向越界 → nil；`height` 不在 [-2cm, 5cm] → nil。
  - **黑白键深度区分**：`depth` 落在黑键区段（≈ [0.018, 0.095]m）且横向贴近某黑键中线 → 黑键；否则按 lateral 取最近白键。
  - 命中半径：白键 `pitch×0.55`，黑键 `pitch×0.6×0.55`。
- `worldPosition(for midi:)`：以中央 C（或左右中点）为锚，按"白键步数 × whiteKeyPitch"外推；黑键 = 相邻两白键中点。
- 关键常量：`estimatedWhiteKeyDepthMeters=0.14`，`estimatedBlackKeyDepthMeters=0.09`。

### 3.3 手指识别管线：FingerTracker

[FingerTracker.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/FingerTracker.swift)，`@MainActor … ObservableObject`。
**真手指弹真琴的核心**：ARFrame → 10 槽手指观测 + 按下/松开事件。

每帧流程（`ingest(frame:viewSize:orientation:)`）：
```
ARSessionDelegate.session(didUpdate:)   [仅 !midiConnected && phase==.ready]
   │ frameStride=2 抽帧（30→15fps）+ visionInFlight 防堆积 + 无 layout 则跳过
   ▼
visionQueue(userInitiated):
   VNDetectHumanHandPoseRequest(maximumHandCount=2)
   → 每只手 5 指尖（thumbTip…littleTip，confidence≥0.3）
   → chirality 判左右手 → slot = (left?0:5)+kind
   ▼ @MainActor processFingerTips():
   每个 tip：图像坐标(y 翻转) → displayTransform → 视图坐标
            → raycastToPlane() 反投影 → world → layout.worldToLocal → layout.midiAt
            → FingerObservation(slot, handedness, fingerKind, screenPoint, worldPoint, local, midi, confidence)
   ▼ 10 槽各自推进 FSM：updateFingerState(slot, obs, now)
   发布 fingerObservations[10]（HUD 指尖可视化用）
```

**单指 FSM**（`updateFingerState`，[FingerTracker.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/FingerTracker.swift#L204-L281)）：

```
idle ──(height<1.2cm 且有 midi，连续 ≥2 帧)──▶ pressed   发 onPress(midi, slot)
pressed/holding ──(height>2.2cm)──▶ idle                  发 onRelease(midi, slot)
pressed/holding ──(贴键但 midi 变了)──▶ pressed(新键)     先 onRelease 旧 → 再 onPress 新（滑键）
pressed/holding ──(midi 不变)──▶ holding
观测丢失 ──(累计 >5 个 ingest 周期)──▶ idle               发 onRelease（丢帧容忍）
```

阈值：`contactHeight=1.2cm`（迟滞下沿）、`releaseHeight=2.2cm`（迟滞上沿）、`pressConfirmFrames=2`、丢失容忍 5 帧、置信度阈值 0.4。

**桥接到内核**（[ARPianoView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ARPianoView.swift#L205-L219)）：
- `onPress(midi)` → midi 是 lane → `pressLaneOn`；否则 `playSoundOnly`。
- `onRelease(midi)` → midi 是 lane → `pressLaneOff`。
- `detach()` 时清回调 + `reset()`（强制释放所有 hold，避免残留 noteOn）。

公开 API：`bind(arView:)` / `updateLayout(_:plane:)` / `reset()` / `ingest(...)` / `onPress` / `onRelease`。

### 3.4 RealityKit 渲染

- `installLanes(layout)`：在 `AnchorEntity(world: planeTransform)` 下，按 lanes 放 5+ 条半透明引导带。
- `refresh()`（每帧）：用 `visibleNotes()` 同步下落音符 box，按 progress 设高度，按判定状态染色（Perfect 绿 / Good 黄 / Miss 红 / tooShort 橙 / 未判蓝）；`updateLaneHighlights()` 高亮即将命中的轨。
- 切歌时 `session.$currentSong` 订阅 → 按新 lanes 重建引导带。

---

## 4. 模拟管线（.flatSim / .arSim）

入口视图 [SimulatorView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/SimulatorView.swift)，靠 `Backdrop`（`.flat` / `.ar3D`）切换两种"长相"，共享同一 `PracticeSession`。

### 4.1 平面模拟（.flat）

纯 2D：`LinearGradient` 背景 + `FallingArea`（下落色块）+ `PianoBody`（钢琴本体）。
`PianoLayout` 计算白/黑键布局，`midiAt` 做触摸命中 → `pressLaneOn/Off`。

### 4.2 AR 模拟（.ar3D）

- [Sim3DBackgroundView](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Sim3DBackgroundView.swift)：RealityKit `.nonAR` 渲染 3D 房间 + 钢琴（C3–B4，14 白键）。`Coordinator` 用 `CADisplayLink` 30fps，每帧 `entity.convert(position:to:nil)` + `ARView.project` 把每个琴键的**前沿点 / 远端点**投到屏幕坐标，写入 `ARSimAlignment`。
- 2D 叠加层全部按投影坐标对齐：`ARFallingArea`（下落色块 + 判定线）、`ARKeyOverlay`（透明 hit area + 贴键光斑，黑键虚拟延长到判定线，`blackBias=0.65`）、`ARSimChrome`（取景框/扫描线装饰，整层 `allowsHitTesting(false)`）、`VLMCalibrateButtonLayer`（单拆出来保证按钮可点而其余区域穿透）。

### 4.3 高低频投影拆分（性能关键）

[Calibration.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Calibration.swift#L279-L350) 把投影状态拆成两个 ObservableObject：

- **`ARSimProjection`（高频）**：`screenCenters` / `keyFarPoints` / `whiteKeyTopY/BottomY` / `whiteKeyScreenWidth`，30fps 全字典写入。只有真正需要每帧重画的视图（下落色块、判定线、命中光斑、命中检测）`@ObservedObject` 订阅它。
- **`ARSimAlignment`（低频）**：持有 `let projection`，外加 `pressedMIDIs` / `vlmCornersScreen` / `vlmStatus` / `vlmRunning` / `viewSize` / `captureSnapshot`。只在少数事件（按键、VLM 校准、尺寸变化）才 publish。

> 关键设计：30fps 投影写入只触发 `projection` 的订阅者，**不会**触发 `alignment` 的 `objectWillChange`，避免全树重渲染。`viewSize` 只在真正变化时 publish。

AR 模拟也能跑 VLM 校准（`VLMCalibrateButtonLayer.runVLMCalibration` → `captureSnapshot` → `calibrator.detectKeyboard` → 画 4 角识别框 5s），用于"伪 AR"演示完整链路。

---

## 5. 曲库与音频

### 5.1 谱面定义

[Song.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Song.swift)：`Song { title, subtitle, difficulty, bpm, timeSignature, lanes, pattern: [Step], explicitNotes?, isImported }`。
- `pattern`（`Step{pitch, duration}`）→ `makeNotes()` 串联生成（cursor 累加）。
- `explicitNotes` 优先（MIDI 导入用，支持和弦/乱序）。
- `SongLibrary` 内置 6 首：小星星 / 玛丽小羊 / 铃儿响叮当（低）、欢乐颂（中）、献给爱丽丝 / 卡农（高）。

### 5.2 MIDI 导入

- [SongStore.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/SongStore.swift)（`@MainActor`）：扫描 bundle MIDI（manifest 10 首）解析成 Song，失败回退 `staticSong`，规范到 C3–C6，按难度排序。
- [MIDIParser.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/MIDIParser.swift)：`MusicSequence`（AudioToolbox）合并所有 track NoteOn，跳过 channel 9 鼓轨，去重；`DifficultyEstimator` 用 nps / span / blackRatio 评难度。

### 5.3 音频

- [PianoSynth.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/PianoSynth.swift)：`AVAudioUnitSampler` + GeneralUser GS SoundFont（SF2）+ reverb；找不到 SF2 回退系统 DLS。
- [Metronome.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Metronome.swift)：合成 click（重音 1600Hz / 弱拍 1000Hz），`tick()` 在每个整数拍发声，`tick()` 由 `PracticeSession.tick()` 调度。
- [MIDIInput.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/MIDIInput.swift)：CoreMIDI UMP 解析 MIDI 1.0（0x2）/ 2.0（0x4）NoteOn/Off → `KeyHit`，并回报 `midiConnected`。

---

## 6. HUD 与导航

- [HUDOverlay.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/HUDOverlay.swift)：叠加全模式之上。
  - `topBar`：home / 曲名 / 模式 / transport / tempo / combo / score / 重新校准。
  - 模拟模式：首玩 `howToPlayCard` → 3s 倒计时 → 开播；`FingerTipsOverlay` 仅在 AR 真机显示。
  - AR 真机：`calibrationOverlay`（searchingPlane / planeReady / capturing / failed / ready）+ "琴键已对齐"toast。
  - `resultCard`：曲终评级 S/A/B/C/D + Perfect/Good/Miss/MaxCombo + 分数 + 再来一次/回主页。
  - `FingerTipsOverlay` + `FingerTipDot`：10 指圆点，命中 midi 时变绿/cyan + 音名 Capsule，`.position(screenPoint)`。
- [WelcomeView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/WelcomeView.swift)：欢迎页（3 模式卡 + 按难度分组选曲 + 开始）。
- [PianistaApp.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/PianistaApp.swift)：`@main`，`ContentView` + dark scheme + 隐藏状态栏。

---

## 7. 调试设施（DEBUG only）

用于在**模拟器上验证 FingerTracker 的按下/释放 FSM**，无需真机摄像头。

- **注入入口** `FingerTracker.ingestSimulated(slots:)`（`#if DEBUG`，[FingerTracker.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/FingerTracker.swift#L87-L104)）：
  绕过 Vision / raycast，直接把构造好的 10 槽 `FingerObservation?` 喂进 `updateFingerState`，每次调用推进一帧。
- **驱动器** [SimulatedFingerDriver.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/SimulatedFingerDriver.swift)（`@MainActor … ObservableObject`，全 `#if DEBUG`）：
  - `enum Scenario`：`basicPressRelease` / `slideSwitch` / `dropoutTolerance` / `multiFinger`。
  - 15fps Timer 驱动 `step()`；`run()` 临时接管 `tracker.onPress/onRelease` 记日志，`stop()/finish()` 还原。
  - 顶层 `nonisolated func midiNoteName(_:) -> String`（避免 actor 隔离问题）。
- **面板** `FingerTrackerDebugPanel`：场景 Picker + 播放/停止 + 日志 ScrollView。
- **接线**（[ContentView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ContentView.swift#L108-L144)）：右上角 toggle 按钮控制 `showFingerDebug`，开则显示 `FingerTipsOverlay` + 左下角面板。

---

## 8. 文件职责清单

| 文件 | 职责 | 关键类型 |
|------|------|----------|
| [PianistaApp.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/PianistaApp.swift) | App 入口 | `@main` |
| [ContentView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ContentView.swift) | 顶层状态 owner + 模式/阶段路由 | `ContentView`, `ARBridge`, `AppMode`, `AppStage` |
| [WelcomeView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/WelcomeView.swift) | 欢迎页（选模式/曲） | `WelcomeView` |
| [PracticeSession.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/PracticeSession.swift) | 谱面/判定/计分/时钟内核 | `PracticeSession`, `ChartNote`, `Judgement`, `HoldResult`, `KeyHit`, `TimeSignature` |
| [Song.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Song.swift) | 谱面定义 + 内置曲库 | `Song`, `Step`, `Difficulty`, `SongLibrary` |
| [SongStore.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/SongStore.swift) | 扫描/解析 bundle MIDI | `SongStore` |
| [MIDIParser.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/MIDIParser.swift) | MusicSequence → Song + 难度评估 | `MIDIParser`, `DifficultyEstimator` |
| [MIDIInput.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/MIDIInput.swift) | CoreMIDI 硬件输入 | `MIDIInput` |
| [PianoSynth.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/PianoSynth.swift) | SF2 钢琴音色合成 | `PianoSynth` |
| [Metronome.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Metronome.swift) | 合成节拍器 | `Metronome` |
| [Calibration.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Calibration.swift) | 琴键几何 + 校准 FSM + AR 模拟投影 | `KeyboardLayout`, `CalibrationState`, `ARSimProjection`, `ARSimAlignment` |
| [VisionCalibrator.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/VisionCalibrator.swift) | VLM 校准协议 + 火山方舟实现 | `VisionCalibrator`, `OpenAICompatibleCalibrator`, `VLMKeyboardObservation` |
| [FingerTracker.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/FingerTracker.swift) | 真手指识别 → 琴键判定 FSM | `FingerTracker`, `FingerObservation`, `Handedness`, `FingerKind` |
| [ARPianoView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/ARPianoView.swift) | AR 真机主视图 + ARSession 协调 | `ARPianoView`, `Coordinator` |
| [SimulatorView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/SimulatorView.swift) | 平面/AR 模拟音游视图 | `SimulatorView`, `PianoLayout`, `ARKeyOverlay` |
| [Sim3DBackgroundView.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/Sim3DBackgroundView.swift) | AR 模拟 3D 房间+钢琴渲染 | `Sim3DBackgroundView` |
| [HUDOverlay.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/HUDOverlay.swift) | 全模式 HUD + 结果卡 + 指尖可视化 | `HUDOverlay`, `FingerTipsOverlay` |
| [SimulatedFingerDriver.swift](file:///Users/bytedance/trae-competition/demo/Pianista/Sources/SimulatedFingerDriver.swift) | DEBUG 手指数据流模拟 | `SimulatedFingerDriver`, `FingerTrackerDebugPanel` |

---

## 9. 构建与运行

[project.yml](file:///Users/bytedance/trae-competition/demo/project.yml)（xcodegen）：

- `SWIFT_VERSION 5.0`，`IPHONEOS_DEPLOYMENT_TARGET 17.0`，`TARGETED_DEVICE_FAMILY 2`（iPad only）。
- 锁横屏（`landscapeLeft/Right`），`NSCameraUsageDescription`，`UIBackgroundModes: audio`，`UIRequiredDeviceCapabilities: arm64 + arkit`。
- 资源：`Assets.xcassets`，MIDI / SoundFonts 用 `type: folder` 引用。
- 环境变量：`PIANISTA_VLM_KEY`（必填，VLM API Key）、`PIANISTA_VLM_MODEL`（可选，推理接入点/模型 ID）。

---

## 10. 关键不变量（迭代时务必维持）

1. **PracticeSession 是唯一判定/计分真相源**：任何模式的输入最终都收敛到 `handleHit` / `pressLaneOn/Off`，不要在视图层另起判定逻辑。
2. **谱面以拍为单位，与 BPM 解耦**：改速度不改谱面。
3. **统一时钟 `CACurrentMediaTime()`**：所有"现在"以 `elapsed = now − startMediaTime` 计。
4. **`midiConnected == true` 时禁用视觉判定**：MIDI 硬件优先，避免重复 noteOn。
5. **FingerTracker FSM 用迟滞 + 多帧确认 + 丢帧容忍**：1.2cm/2.2cm 双阈值、2 帧确认、5 帧丢失容忍——抗抖动的核心，调参须保持迟滞关系（contact < release）。
6. **AR 模拟投影高低频拆分**：高频写 `ARSimProjection`，低频写 `ARSimAlignment`，不要把每帧投影塞进 alignment，否则全树重渲染。
7. **校准坐标约定**：VLM corners 顺序固定 左上→右上→右下→左下；归一化原点左上。
8. **DEBUG 注入复用真实 FSM**：`ingestSimulated` 直接喂 `updateFingerState`，验证逻辑与真机一致，不另写分支。

---

## 11. 扩展点（后续迭代方向）

- **新增模式**：在 `AppMode` 加 case，`practicingLayer` 加分支，复用 `PracticeSession`。
- **新增 VLM 厂商**：实现 `VisionCalibrator` 协议即可热插拔。
- **谱面来源扩展**：`Song.explicitNotes` 已支持和弦/乱序，可接入更复杂 MIDI / 自定义谱面格式。
- **手指识别增强**：FingerTracker 当前用单帧 height 阈值；可引入速度/时序特征、按键力度估计、双手分工提示。
- **黑键判定精度**：`midiAt` 的黑键深度区段与命中半径是经验值，真机数据可校准 `estimatedBlackKeyDepthMeters` 等常量。
- **多人/录播/回放**：基于统一时钟 + KeyHit 流，可加录制与回放。
- **难度自适应**：`DifficultyEstimator` 已产出 nps/span/blackRatio，可驱动动态降速/提示。
