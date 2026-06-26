# Pianista · iPad ARKit + 多模态大模型 Demo

> 录制真机演示视频用的最小可跑 Demo。核心闭环：**水平面检测 → 一次 VLM 校准 → ARKit 锁定琴键 → MIDI 实时判定 → 音游化反馈**。不需要任何贴纸或参考图。

## 一、依赖

- Xcode 26（已确认环境就绪）
- 一台 iPad Pro / iPad Air（M1 及以上，iPadOS 17+）
- 一台带 USB-MIDI 输出的电子琴 + USB-C 转接线；或支持蓝牙 MIDI 的电子琴
- 一个火山方舟（Ark）账号 + 视觉模型 API Key（默认走豆包视觉；详见第七节）

## 二、在 Xcode 中打开并运行

我已经用 [xcodegen](https://github.com/yonsm/XcodeGen) 生成了现成的工程，**直接打开 `Pianista.xcodeproj` 即可**：

```bash
open /Users/bytedance/trae-competition/demo/Pianista.xcodeproj
```

1. Xcode 打开后：Project → Target `Pianista` → Signing & Capabilities → 勾选 **Automatically manage signing**，选你的 Team
2. **Edit Scheme → Run → Arguments → Environment Variables** 新增（详见第十一节关于 key 安全）：
   - `PIANISTA_VLM_KEY` = 你的火山方舟 API Key
   - `PIANISTA_VLM_MODEL` = （可选）方舟"推理接入点"ID 或豆包视觉模型 ID，留空则用默认值
3. 选择真机（iPad），Run

> 如果改了源码结构或想重新生成工程：
> ```bash
> brew install xcodegen   # 一次性安装
> cd /Users/bytedance/trae-competition/demo
> xcodegen generate
> ```
> 配置文件是 [project.yml](project.yml)。

## 三、Demo 形态（用户视角）

App 内有三种模式（详见第五节架构总览），欢迎页选择进入，HUD 顶部按钮亦可切换：**平面模拟**（纯 2D，零设备要求）、**AR 模拟**（3D 房间伪 AR，无需摄像头）、**AR 真机**（真琴 + 摄像头识别真手指 / MIDI 硬件）。

### AR 真机场景（真琴 + 真机）

| 阶段 | UI | 说明 |
|---|---|---|
| 启动 | "请把摄像头对准电子琴" + 转圈 | 等待 ARKit 探测到水平面 |
| 平面就绪 | 底部出现 "AI 识别琴键" 按钮 | 用户对准琴 + 点按钮 |
| 校准中 | 全屏遮罩 + "正在用多模态大模型识别琴键…" | 1–2s 等待 VLM 返回 |
| 校准完成 | 顶部弹"琴键已对齐 · 请勿移动电子琴"toast；引导带贴到琴键上方、音符开始下落 | 进入正式练习 |
| 练习中 | 真手指识别（摄像头）或 MIDI 实时判定，Perfect / Good / Miss / 松手太早 弹幕；指尖圆点叠加 | 录屏主场景 |
| 误触/移动琴 | 右上角"🔁 重新对齐"按钮一键回到校准 | 谱面进度自动暂停，重新校准完后无缝续播 |

> 真手指识别：未接 MIDI 硬件时，摄像头通过 Vision 手部姿态识别 10 指，反投影到琴面判定按下/松开；接了 MIDI 硬件则自动切到硬件输入、关闭视觉判定。

### 模拟场景（平面模拟 / AR 模拟，不需要琴 / 不需要 AR）

| 元素 | 说明 |
|---|---|
| 屏幕下半部 | 真实样式钢琴键盘（白键 + 黑键叠加），自动跟随当前曲目 lanes 重建 |
| 屏幕上半部 | 下落音符 + 判定线（贴在键盘顶部，青色发光） |
| 触摸交互 | 按住一个键 = Note On，松开 = Note Off；手指滑到另一个键会自动释放原键 |
| 计分 / 长按 | 与 AR 真机场景完全一致，复用同一个 `PracticeSession` |
| AR 模拟特有 | RealityKit 3D 房间背景 + 取景框/扫描线装饰，营造"摄像头拍真琴"观感，也可跑一次 VLM 校准演示 |

模拟场景跳过 ARKit 校准流程，进入即可弹奏，适合在没有真琴时调试谱面 / 录视频。

## 四、技术决策

| 模块 | 选型 | 关键理由 |
|---|---|---|
| AR 锚定 | `ARWorldTrackingConfiguration` + `planeDetection: .horizontal` | 不需要任何物理参考物；丢图也能保持位姿 |
| 琴键识别 | **豆包视觉（火山方舟 Ark）一次性视觉理解** | 不需训练模型；跨琴型零适配；只在校准时调用一次，不影响 60fps |
| 反投影 | `ARView.raycast(.existingPlaneGeometry)` + 备用射线-平面交点 | 优先用 ARKit 原生几何，失败时 fallback 到手算 |
| 几何外推 | 已知 C4 + 白键间距标准 23.5mm，按白键索引外推 | VLM 像素级误差 → 几何上能收敛到 ±2mm |
| MIDI 输入 | CoreMIDI UMP（1.0 + 2.0 双协议） | 延迟 1–5ms，对 80ms Perfect 窗口足够 |
| 时钟 | `CACurrentMediaTime()` 全局统一基准 | MIDI 回调与 CADisplayLink 共用时钟，无漂移 |
| Fallback | MIDI 未连接时显示屏幕 5 键 | 录制时琴临时掉线也能继续 |

## 五、技术架构总览

> 本节是架构速查；完整版（含数据流图、API 签名、关键不变量、扩展点）见 [docs/architecture-spec.md](../docs/architecture-spec.md)，后续迭代以该文档为基准。

### 5.1 三种运行模式（AppMode）

同一套谱面 / 判定 / 计分内核（`PracticeSession`），在三种"外壳"下渲染与采集输入：

| 模式 | enum | 输入来源 | 渲染 | 设备要求 |
|------|------|----------|------|----------|
| 平面模拟 | `.flatSim` | 屏幕触摸 | 纯 2D 背景 + 钢琴 | 零（任意模拟器） |
| AR 模拟 | `.arSim` | 屏幕触摸 | RealityKit `.nonAR` 3D 房间 + 钢琴 | 无需摄像头 |
| AR 真机 | `.arReal` | 摄像头识别真手指 / MIDI 硬件 | ARKit 实景 + RealityKit 叠加 | iPad + ARKit + 摄像头 |

两阶段：`.welcome`（[WelcomeView](Pianista/Sources/WelcomeView.swift)）→ `.practicing`。模式/阶段路由在 [ContentView.swift](Pianista/Sources/ContentView.swift)。

### 5.2 顶层依赖注入

`ContentView` 是所有共享状态的 owner（`@StateObject`）：

```
ContentView
├── PracticeSession   谱面/判定/计分/时钟/音频（所有模式共享内核，唯一真相源）
├── CalibrationState  AR 真机校准 FSM
├── ARBridge          SwiftUI 按钮 → ARPianoView.Coordinator 的桥
├── SongStore         曲库（扫描 bundle MIDI → Song）
├── ARSimAlignment    AR 模拟 3D 钢琴 ↔ 屏幕投影（含高频子对象 projection）
├── FingerTracker     真手指识别 → 琴键判定
└── (DEBUG) SimulatedFingerDriver  模拟数据流，验证 FingerTracker FSM
        ├─ .arReal  → ARPianoView
        ├─ .arSim   → SimulatorView(backdrop:.ar3D)
        ├─ .flatSim → SimulatorView(backdrop:.flat)
        └─ 全模式  → HUDOverlay
```

### 5.3 两条核心管线

**AR 真机校准管线**（[ARPianoView.swift](Pianista/Sources/ARPianoView.swift)）：

```
水平面检测 → 用户点"AI 识别琴键" → 抓帧 → VLM(detectKeyboard) → 4 角+中央C+白键数
  → unproject 反投影到平面 → KeyboardLayout → 引导带 + finishCapture(.ready) + fingerTracker.updateLayout
```

**真手指识别管线**（[FingerTracker.swift](Pianista/Sources/FingerTracker.swift)）：

```
ARFrame（抽帧 30→15fps）→ VNDetectHumanHandPoseRequest（2 手×5 指）→ 反投影到琴面
  → KeyboardLayout.worldToLocal/midiAt → 10 槽单指 FSM → onPress/onRelease → PracticeSession
单指 FSM：idle ─(height<1.2cm,连续≥2帧)→ pressed → holding ─(height>2.2cm)→ idle
          迟滞双阈值 1.2/2.2cm + 滑键切换（先 release 再 press）+ 5 帧丢失容忍
```

**模拟管线**（[SimulatorView.swift](Pianista/Sources/SimulatorView.swift)）：`.flat` 纯 2D；`.ar3D` 用 [Sim3DBackgroundView](Pianista/Sources/Sim3DBackgroundView.swift) 渲染 3D 钢琴，30fps 把琴键前沿/远端投到屏幕坐标。**高低频投影拆分**：高频写 `ARSimProjection`，低频写 `ARSimAlignment`，避免全树重渲染。

### 5.4 文件职责速查

| 文件 | 职责 |
|------|------|
| [ContentView.swift](Pianista/Sources/ContentView.swift) | 顶层状态 owner + 模式/阶段路由 |
| [PracticeSession.swift](Pianista/Sources/PracticeSession.swift) | 谱面/判定/计分/时钟内核（唯一真相源） |
| [Song.swift](Pianista/Sources/Song.swift) / [SongStore.swift](Pianista/Sources/SongStore.swift) / [MIDIParser.swift](Pianista/Sources/MIDIParser.swift) | 谱面定义 / 曲库 / MIDI 解析 |
| [Calibration.swift](Pianista/Sources/Calibration.swift) | 琴键几何 `KeyboardLayout` + 校准 FSM + AR 模拟投影 |
| [VisionCalibrator.swift](Pianista/Sources/VisionCalibrator.swift) | VLM 校准协议 + 火山方舟实现 |
| [FingerTracker.swift](Pianista/Sources/FingerTracker.swift) | 真手指识别 → 琴键判定 FSM |
| [ARPianoView.swift](Pianista/Sources/ARPianoView.swift) | AR 真机主视图 + ARSession 协调 |
| [SimulatorView.swift](Pianista/Sources/SimulatorView.swift) / [Sim3DBackgroundView.swift](Pianista/Sources/Sim3DBackgroundView.swift) | 模拟音游视图 / 3D 房间渲染 |
| [HUDOverlay.swift](Pianista/Sources/HUDOverlay.swift) | 全模式 HUD + 结果卡 + 指尖可视化 |
| [MIDIInput.swift](Pianista/Sources/MIDIInput.swift) / [PianoSynth.swift](Pianista/Sources/PianoSynth.swift) / [Metronome.swift](Pianista/Sources/Metronome.swift) | MIDI 硬件 / 音色合成 / 节拍器 |
| [SimulatedFingerDriver.swift](Pianista/Sources/SimulatedFingerDriver.swift) | DEBUG 手指数据流模拟（验证 FSM） |

### 5.5 关键不变量（迭代须维持）

1. `PracticeSession` 是唯一判定/计分真相源——所有输入收敛到 `handleHit` / `pressLaneOn/Off`，不在视图层另起判定。
2. 谱面以拍为单位、与 BPM 解耦；统一时钟 `CACurrentMediaTime()`。
3. `midiConnected == true` 时禁用视觉判定，MIDI 硬件优先。
4. FingerTracker FSM 须保持迟滞关系（contact 1.2cm < release 2.2cm）+ 多帧确认 + 丢帧容忍。
5. AR 模拟投影保持高低频拆分（高频 `ARSimProjection` / 低频 `ARSimAlignment`）。
6. VLM corners 顺序固定：左上→右上→右下→左下，归一化原点左上。

## 六、节奏 / 节拍器 / BPM

- 谱面以**拍**为单位（不是秒）：`ChartNote.beat` + `ChartNote.durationBeats`，与 BPM 完全解耦，切歌 / 改速度无需重写谱面
- 节拍器：每拍合成 click 声，每小节第一拍为高频强拍（1600Hz）、其余为弱拍（1000Hz）
- HUD 顶部圆点跟随当前拍位高亮，强拍为绿色
- 底部条可拖动 BPM 滑杆（40–180）和点击节拍器图标开关
- AR 下落条会按时值拉伸——四分音符是矮方块，二分音符是 2 倍高的柱子

## 七、选曲 + 长按时值判定

点击 HUD 左上角"STAGE"徽章，弹出选曲面板，按难度分组：

| 难度 | 曲目 | 拍号 / BPM | 特点 |
|---|---|---|---|
| 🟢 低 | 小星星 | 4/4 · 100 | 全白键 C–A，四分/二分音符 |
| 🟡 中 | 欢乐颂 | 4/4 · 120 | 全白键 C–G，加入附点节奏 |
| 🔴 高 | 献给爱丽丝 · 主题 A | 3/8 · 80 | 含黑键 D#5，连续八分音符 |

**长按判定**：MIDI Note On 入选时打 Perfect/Good 评级；Note Off 时计算实际持续时长占目标时值的比例：
- 比例 ≥ 60% → `held`（持续完整）
- 比例 < 60% → `tooShort`，原 Perfect 降级为 Good，HUD 弹出"松手太早"提示，AR 音符变橙
- 按住超过目标时值 + 0.4s 仍未松开自动收尾为 `held`（避免一直挂在屏幕上）

切歌即重置进度，并按新 lanes 重建引导带（数量与位置自动跟随，比如 Für Elise 是 6 条含黑键）。

## 八、判定参数（可在 [PracticeSession.swift](Pianista/Sources/PracticeSession.swift) 顶部调）

- `bpm`：随 `currentSong` 自动设置，可拖滑杆覆盖
- `leadInBeats = 2.0`（起始静默 2 拍）
- `noteFallBeats = 4.0`（音符从顶端落到判定线需 4 拍）
- `perfectWindow = 0.08s`（±80ms）
- `goodWindow = 0.18s`（±180ms）
- `holdMinimumRatio = 0.6`（长音持续比例阈值）

## 九、重新对齐 / 移动琴怎么办？

只要电子琴在物理空间里**不动**，iPad 可以随意挪——ARKit 的 VIO 会持续跟踪位姿，引导带保持贴合。

如果琴被碰到/挪动了，或者校准初次结果不准：
1. 点击 HUD 右上角"🔁 重新对齐"按钮
2. 谱面时钟自动暂停（保留进度），phase 回到 `.planeReady`，但旧 layout 保留显示直到新结果到来
3. 重新对准琴、点"AI 识别琴键"，校准完成后顶部再弹一次"琴键已对齐 · 请勿移动电子琴"toast，谱面从暂停点续播

## 十、录屏建议

1. iPad 连 Mac → QuickTime → 新建影片录制 → 来源选 iPad
2. **镜头脚本**：
   - 0:00–0:08 启动后摄像头对琴，"AI 识别琴键" 按钮闪现 → 点击
   - 0:08–0:11 校准遮罩 → 引导带"砰"一下贴上琴键 → 顶部"琴键已对齐"toast
   - 0:11–0:25 节拍器先响 2 拍预备 → 弹「小星星」前 6 个四分音符 → Perfect 弹幕
   - 0:25–0:32 "亮晶晶" 二分音符变成高柱子，故意提前松手 → "松手太早" + 橙色方块
   - 0:32–0:42 点 STAGE 切到「献给爱丽丝」→ 引导带变 6 条含黑键，3/8 节奏指示器
   - 0:42–0:50 故意碰一下琴 → 点"🔁 重新对齐" → 重新校准 → 续播
3. **录屏技巧**：iPad 用三脚架架在琴上方 30cm 处俯拍，可保证 ARKit 平面检测一次就过

## 十一、火山方舟（Ark）配置

1. 登录 [火山方舟控制台](https://console.volcengine.com/ark)
2. **API Key**：右上角"API Key 管理" → 创建 → 复制后填到 `PIANISTA_VLM_KEY`
3. **模型**：两种方式二选一
   - **直接用预置模型**（推荐）：默认走 `doubao-seed-2-1-pro-260628`，无需额外配置
   - **创建推理接入点**：模型广场 → 选豆包视觉 → 创建接入点 → 复制 `ep-...` ID 填到 `PIANISTA_VLM_MODEL`
4. Endpoint 已硬编码为 `https://ark.cn-beijing.volces.com/api/v3/chat/completions`，方舟全国通用

切其它厂商只需改 [VisionCalibrator.swift](Pianista/Sources/VisionCalibrator.swift) 里 `endpoint` 默认值，prompt 和 JSON schema 通用。

## 十二、API Key 怎么不进源码

**核心原则**：源码里只有占位 `"REPLACE_ME"`（[ContentView.swift](Pianista/Sources/ContentView.swift)），真实 key 通过 **Xcode Scheme 环境变量** 注入到 app 进程。

### Key 实际存储在哪里

填进去之后，Xcode 会把它写到这个文件：

```
demo/Pianista.xcodeproj/xcuserdata/<你的用户名>.xcuserdatad/xcschemes/xcschememanagement.plist
```

`xcuserdata/` 已经在 [.gitignore](.gitignore) 里屏蔽了，**永远不会被 commit**。这个目录是 Xcode 的"user-local"区域，每个开发者本地一份，互不可见。

> ⚠️ 千万不要把 scheme 移到 `xcshareddata/`（即 Edit Scheme 弹窗里底部的 "Shared" 复选框不要勾）。一勾就会进 Git，相当于 key 公开。

### 操作步骤

1. Xcode 顶栏：**Product → Scheme → Edit Scheme...**
2. 左侧选 **Run** → 顶部切到 **Arguments** Tab
3. 下方 **Environment Variables** 区域，点 `+`：
   - Name: `PIANISTA_VLM_KEY`，Value: `你的方舟 key`
   - Name: `PIANISTA_VLM_MODEL`，Value: 留空 / 或填 `ep-...` / 或填具体模型 ID
4. **底部不要勾 Shared**（默认就是不勾）
5. Close → 直接 Run

### 验证 key 不在仓库

```bash
git -C /Users/bytedance/trae-competition status
git -C /Users/bytedance/trae-competition ls-files demo/ | grep -i user || echo "✅ 没有 xcuserdata 被追踪"
git -C /Users/bytedance/trae-competition grep -i "sk-" demo/ Pianista/ 2>/dev/null || echo "✅ 仓库里没有疑似 key 字符串"
```

### 如果不想用 Scheme 环境变量

- **`.env` + 启动脚本**：`source demo/.env && open demo/Pianista.xcodeproj`，Xcode 会继承父进程的环境变量。`.env` 已在 .gitignore
- **`Secrets.xcconfig`**：`PIANISTA_VLM_KEY = sk-xxx`，project.yml 里 `configFiles` 引用，Info.plist 用 `$(PIANISTA_VLM_KEY)` 占位 → 运行时读 `Bundle.main.infoDictionary`。注意：这种方式 key 会被打进 .ipa 字符串，**只适合自己录视频，不要发 App Store**
- **真要发布**：起一台中转服务（Cloudflare Worker / Vercel Edge / 自家 ECS），iPad → 中转 → 方舟。客户端只持你自己的短期 token，方舟 key 留服务端。这是唯一能扛逆向的方案