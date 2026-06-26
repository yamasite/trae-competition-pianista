import SwiftUI
import RealityKit
import UIKit

/// AR 模拟模式的 3D 场景：RealityKit + nonAR 相机渲染一台带房间布景的 3D 钢琴，
/// 相机会以缓慢的手持节奏左右/上下小幅摆动，模拟"用 iPad 拍真琴"的取景感。
///
/// 这层 3D 场景是这个模式的"真实物体"。
/// Coordinator 每帧用 `ARView.project(_:)` 把 3D 钢琴的每个琴键中心投到屏幕坐标，
/// 通过 `ARSimAlignment` 暴露给 SwiftUI 层（下落色块/贴键光斑/触摸命中都依赖它）。
struct Sim3DBackgroundView: UIViewRepresentable {
    @ObservedObject var alignment: ARSimAlignment
    /// 提供"光柱什么时候落到哪个琴键"的信号，让 3D 琴键本体能在命中前/命中时发光。
    @ObservedObject var session: PracticeSession

    /// 显示音域：固定 2 个八度（C3 ~ B4），共 14 个白键 + 10 个黑键
    static let lowestMIDI: UInt8 = 48
    static let highestMIDI: UInt8 = 71

    func makeUIView(context: Context) -> ARView {
        // .nonAR 不开相机不走 ARKit，纯 Metal 渲染，模拟器/真机都能跑
        let view = SizeReportingARView(frame: .zero,
                                       cameraMode: .nonAR,
                                       automaticallyConfigureSession: false)
        view.isUserInteractionEnabled = false
        view.renderOptions.insert(.disableMotionBlur)
        view.environment.background = .color(UIColor(red: 0.06,
                                                     green: 0.05,
                                                     blue: 0.04,
                                                     alpha: 1))

        let camera = installCamera(in: view)
        let keyEntities = installScene(in: view)
        context.coordinator.bind(view: view,
                                 camera: camera,
                                 keyEntities: keyEntities,
                                 alignment: alignment,
                                 session: session)
        // 让 ARView layout 变化时立刻触发一次投影——首次进入、旋转、sheet 弹出/收起、
        // Split View 等场景下，bounds 一确定就能马上把 screenCenters / viewSize 同步写到
        // ARSimAlignment，避免叠加层和琴键投影第一帧错位。
        view.onLayoutChange = { [weak coordinator = context.coordinator] in
            coordinator?.handleLayoutChange()
        }
        alignment.captureSnapshot = { [weak view] completion in
            guard let view = view else { completion(nil); return }
            view.snapshot(saveToHDR: false) { image in
                completion(image)
            }
        }
        return view
    }

    func updateUIView(_ uiView: ARView, context: Context) { }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleUIView(_ uiView: ARView, coordinator: Coordinator) {
        coordinator.stop()
    }

    // MARK: - 相机 + 摆动

    private func installCamera(in view: ARView) -> PerspectiveCamera {
        let cameraAnchor = AnchorEntity(world: .zero)
        let camera = PerspectiveCamera()
        // 50° 垂直 FOV：在 iPad 竖屏 aspect (~0.75) 下水平 FOV ≈ 39°
        // 配合下面的相机距离，14 个白键基本横向铺满，不留无效背景
        camera.camera.fieldOfViewInDegrees = 50
        cameraAnchor.addChild(camera)
        view.scene.addAnchor(cameraAnchor)
        return camera
    }

    @MainActor
    final class Coordinator {
        private weak var camera: PerspectiveCamera?
        private weak var arView: ARView?
        private weak var alignment: ARSimAlignment?
        private weak var session: PracticeSession?
        /// 每个琴键的中心实体（世界坐标用 entity.position(relativeTo: nil) 拿）
        private var keyEntities: [UInt8: Entity] = [:]
        /// 每个琴键顶上的"发光薄片"——按下时变暖光，光柱将至时变冷光
        private var keyGlowEntities: [UInt8: ModelEntity] = [:]
        /// 每个琴键自身在 local 系下的"前沿点"（最靠近相机的那条边的顶面中点）。
        /// 投影时用 entity.convert(position:to:) 把这个点转到世界系，
        /// 自动包含 pianoRoot 旋转、entity 自身按下动画、整体平移等所有父子变换。
        /// 白键、黑键深度不同，必须各自记录。
        private var keyFrontLocal: [UInt8: SIMD3<Float>] = [:]
        /// 每个琴键的"远端点"（靠琴体那一侧的顶面中点）local 系坐标
        private var keyFarLocal: [UInt8: SIMD3<Float>] = [:]
        /// 每个琴键的"未按下基准 y"（local y），按下时下沉、松开时回弹
        private var keyBaselineY: [UInt8: Float] = [:]
        /// 每个琴键的当前按下进度（0=完全抬起，1=完全按下）——做缓动用
        private var keyPressLevel: [UInt8: Float] = [:]
        /// 每个琴键的"光柱落点强度"缓动状态（0~1）
        private var keyLandingLevel: [UInt8: Float] = [:]
        /// 命中后的"庆祝高亮"剩余时间（秒）——让琴键 perfect/good 命中后短暂闪亮
        private var keyHitFlash: [UInt8: Float] = [:]
        /// 白键顶面世界 y / 底面世界 y（用于 ARSimAlignment 推下落区底沿）
        private var whiteTopY: Float = 0
        private var whiteBottomY: Float = 0
        /// 白键前沿 z 偏移（= whiteD/2）。判定线、命中点都投到这条边上，
        /// 让色块"落"在玩家真正会按的那条最靠近相机的边沿，不留空白。
        private var whiteFrontZOffset: Float = 0
        private var displayLink: CADisplayLink?
        private var t0: CFTimeInterval = CACurrentMediaTime()
        private var lastT: CFTimeInterval = CACurrentMediaTime()

        /// 相机的"基准位"和"看向目标点"
        /// 用 FOV 50° + 相机 z≈0.45 让 14 个白键横向几乎贴满屏幕，
        /// 微微俯视让琴键纵向也吃满下半屏。下落区在上半屏铺色块。
        private let basePosition = SIMD3<Float>(0, 0.18, 0.13)
        private let baseLookAt = SIMD3<Float>(0, -0.02, -0.35)

        func bind(view: ARView,
                  camera: PerspectiveCamera,
                  keyEntities: KeyEntities,
                  alignment: ARSimAlignment,
                  session: PracticeSession) {
            self.arView = view
            self.camera = camera
            self.alignment = alignment
            self.session = session
            self.keyEntities = keyEntities.byMIDI
            self.keyGlowEntities = keyEntities.glowByMIDI
            self.keyFrontLocal = keyEntities.frontLocalByMIDI
            self.keyFarLocal = keyEntities.farLocalByMIDI
            self.whiteTopY = keyEntities.whiteTopY
            self.whiteBottomY = keyEntities.whiteBottomY
            self.whiteFrontZOffset = keyEntities.whiteFrontZOffset
            // 记下每个琴键的初始 local y，作为"未按下基准位"
            for (midi, entity) in keyEntities.byMIDI {
                keyBaselineY[midi] = entity.position.y
                keyPressLevel[midi] = 0
                keyLandingLevel[midi] = 0
                keyHitFlash[midi] = 0
            }
            apply(time: 0)
            projectKeysToScreen()
            startLink()
        }

        func stop() {
            displayLink?.invalidate()
            displayLink = nil
        }

        /// ARView 完成一次 layout（首次或 bounds 变化）后立刻被调用，
        /// 让 screenCenters / viewSize 在第一帧就和 arView.bounds 同步。
        /// 否则要等到 CADisplayLink 第一次 tick（最坏可能滞后 ~33ms），
        /// 期间叠加层会以默认值渲染，造成视觉跳动 + 第一拍触摸可能落到错位的旧坐标。
        func handleLayoutChange() {
            projectKeysToScreen()
        }

        private func startLink() {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.preferredFramesPerSecond = 30
            link.add(to: .main, forMode: .common)
            self.displayLink = link
        }

        @objc private func tick() {
            let now = CACurrentMediaTime()
            let dt = Float(max(1.0 / 120, min(0.1, now - lastT)))
            lastT = now
            let t = now - t0
            apply(time: Float(t))
            animatePressedKeys(dt: dt)
            animateKeyLanding(dt: dt)
            projectKeysToScreen()
        }

        /// 让被按下的琴键往下沉、被松开的回弹——给玩家明确的"按到了"反馈。
        ///
        /// 注意：故意只做"下沉"不做"绕 x 轴旋转"。
        /// 旋转会让琴键前沿/远端在屏幕上漂移几像素，影响投影锚点稳定性。
        /// 仅下沉（沿 y 轴，远离相机的方向）几乎不改变屏幕投影坐标，命中区稳定。
        private func animatePressedKeys(dt: Float) {
            guard let pressed = alignment?.pressedMIDIs else { return }
            let pressDepth: Float = 0.006        // 按下时下沉 6mm
            for (midi, entity) in keyEntities {
                let baselineY = keyBaselineY[midi] ?? entity.position.y
                let target: Float = pressed.contains(midi) ? 1.0 : 0.0
                var level = keyPressLevel[midi] ?? 0
                // 用一阶低通做缓动：按下 ~120ms 到位，松开 ~180ms 回弹
                let tau: Float = (target > level) ? 0.04 : 0.06
                let alpha = min(1, dt / tau)
                level += (target - level) * alpha
                keyPressLevel[midi] = level
                entity.position.y = baselineY - pressDepth * level
            }
        }

        /// 让"光柱即将落到的琴键"自身发光——把光柱抵达和琴键发亮关联起来，
        /// 玩家既能从光柱看到节奏，也能从琴键面本身看到"该按这个"。
        private func animateKeyLanding(dt: Float) {
            // 计算每个 lane MIDI 此刻最强的"落点强度"
            // progress=0.85 起开始亮，progress=1.0 时最亮；命中后 keyHitFlash 接管一段时间
            var landingTarget: [UInt8: Float] = [:]
            if let session = session {
                let lanes = session.lanes
                for item in session.visibleNotes() {
                    guard item.lane >= 0 && item.lane < lanes.count else { continue }
                    let midi = lanes[item.lane]
                    if item.note.judged == nil {
                        let p = Float(item.progress)
                        if p > 0.85 && p < 1.08 {
                            let s = max(0, min(1, (p - 0.85) / 0.15))
                            landingTarget[midi] = max(landingTarget[midi] ?? 0, s)
                        }
                    } else if item.note.judged == .perfect || item.note.judged == .good {
                        let p = Float(item.progress)
                        // 命中瞬间触发一次 0.45s 的高亮窗
                        if p >= 1.0 && p < 1.08 {
                            keyHitFlash[midi] = max(keyHitFlash[midi] ?? 0, 0.45)
                        }
                    }
                }
            }

            for (midi, glow) in keyGlowEntities {
                // 落点强度缓动
                let target = landingTarget[midi] ?? 0
                var level = keyLandingLevel[midi] ?? 0
                let tau: Float = (target > level) ? 0.06 : 0.18
                level += (target - level) * min(1, dt / tau)
                keyLandingLevel[midi] = level

                // 命中闪光倒计时
                var flash = keyHitFlash[midi] ?? 0
                flash = max(0, flash - dt)
                keyHitFlash[midi] = flash
                let flashLevel = min(1, flash / 0.25)

                let pressLevel = keyPressLevel[midi] ?? 0
                updateGlowMaterial(entity: glow,
                                   landing: level,
                                   pressed: pressLevel,
                                   hitFlash: flashLevel)
            }
        }

        /// 用一个 UnlitMaterial 表达三种状态的叠加：
        ///   - landing（光柱即将命中）：冷青色，越接近判定线越亮
        ///   - pressed（玩家按下）：暖金色
        ///   - hitFlash（perfect/good 后短暂）：明亮的绿色高光
        /// UnlitMaterial 不受场景灯光影响，颜色变化清晰可见。
        private func updateGlowMaterial(entity: ModelEntity,
                                        landing: Float,
                                        pressed: Float,
                                        hitFlash: Float) {
            // 任何一种状态有亮度就让"发光板"可见
            let intensity = max(landing, max(pressed, hitFlash))
            if intensity < 0.02 {
                entity.isEnabled = false
                return
            }
            entity.isEnabled = true

            // 颜色混合：hitFlash > pressed > landing 优先级，
            // 但 landing 始终至少贡献淡淡冷光
            let landingColor = SIMD3<Float>(0.30, 0.85, 1.00)  // 青蓝
            let pressedColor = SIMD3<Float>(1.00, 0.78, 0.30)  // 暖金
            let hitColor     = SIMD3<Float>(0.45, 1.00, 0.55)  // 明亮的绿

            var rgb = landingColor * landing
            rgb = mix(rgb, pressedColor, t: min(1, pressed))
            rgb = mix(rgb, hitColor, t: min(1, hitFlash))

            let alpha = min(1.0, 0.35 + 0.55 * intensity)
            let uiColor = UIColor(red: CGFloat(rgb.x),
                                  green: CGFloat(rgb.y),
                                  blue: CGFloat(rgb.z),
                                  alpha: CGFloat(alpha))
            var mat = UnlitMaterial(color: uiColor)
            mat.blending = .transparent(opacity: .init(floatLiteral: Float(alpha)))
            entity.model?.materials = [mat]
        }

        private func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, t: Float) -> SIMD3<Float> {
            let k = max(0, min(1, t))
            return a * (1 - k) + b * k
        }

        /// 缓慢的"手持取景"摆动：幅度极小，仅为了"有生命感"。
        /// 因为我们用 ARView.project 实时投影琴键位置，摆动幅度对叠加层精度没有影响。
        private func apply(time t: Float) {
            guard let camera = camera else { return }
            let dx = sin(t * 0.35) * 0.012      // ±1.2cm 横向
            let dy = sin(t * 0.55 + 1.2) * 0.006 // ±6mm 上下
            let dz = sin(t * 0.25 + 0.7) * 0.006 // ±6mm 前后
            let pos = basePosition + SIMD3(dx, dy, dz)

            let lookDx = sin(t * 0.3 + 0.4) * 0.004
            let look = baseLookAt + SIMD3(lookDx, 0, 0)

            camera.position = pos
            camera.look(at: look, from: pos, relativeTo: nil)
        }

        /// 把每个琴键的"前沿点"和"远端点"投到屏幕坐标，写入 ARSimAlignment。
        ///
        /// 关键：用 `entity.convert(position:to:nil)` 把 local 系坐标转到世界系，
        /// 这样会自动包含：
        ///   - pianoRoot 的整体旋转（前倾 ~3.4°）
        ///   - 琴键自身的按下动画（position.y 下沉 + 绕 x 轴旋转）
        ///   - 任何祖先 entity 的位移/缩放
        /// 比手动用 entity.position(relativeTo: nil) + 固定 z 偏移精确得多——
        /// 后者在父节点有旋转时算出来的"前沿"会偏到琴键面外（这就是判定不准的根因）。
        private func projectKeysToScreen() {
            guard let arView = arView, let alignment = alignment else { return }
            guard arView.bounds.width > 1 else { return }

            var centers: [UInt8: CGPoint] = [:]
            var farPoints: [UInt8: CGPoint] = [:]
            var widthsSum: CGFloat = 0
            var widthsCount = 0
            var lastWhiteScreenX: CGFloat?
            var lastWhiteMIDI: UInt8?

            for midi in Sim3DBackgroundView.lowestMIDI...Sim3DBackgroundView.highestMIDI {
                guard let entity = keyEntities[midi],
                      let frontLocal = keyFrontLocal[midi],
                      let farLocal = keyFarLocal[midi] else { continue }

                let frontWorld = entity.convert(position: frontLocal, to: nil)
                let farWorld = entity.convert(position: farLocal, to: nil)

                guard let nearScreen = arView.project(frontWorld) else { continue }
                let p = CGPoint(x: CGFloat(nearScreen.x), y: CGFloat(nearScreen.y))
                centers[midi] = p
                if let s = arView.project(farWorld) {
                    farPoints[midi] = CGPoint(x: CGFloat(s.x), y: CGFloat(s.y))
                }
                if !Self.isBlack(midi) {
                    if let lastX = lastWhiteScreenX, let lastM = lastWhiteMIDI {
                        let steps = Self.whiteKeyDistance(lastM, midi)
                        if steps > 0 {
                            widthsSum += abs(p.x - lastX) / CGFloat(steps)
                            widthsCount += 1
                        }
                    }
                    lastWhiteScreenX = p.x
                    lastWhiteMIDI = midi
                }
            }

            let avgWhiteW: CGFloat = widthsCount > 0
                ? widthsSum / CGFloat(widthsCount)
                : 30

            // 判定线 y：取所有白键前沿 y 的平均（每个白键各自的 convert 已经包含 pianoRoot 倾斜）。
            // 不用单个锚点：相机左右摆动 + pianoRoot 倾斜让不同位置的白键前沿 y 略有差异，
            // 平均能稳定。底面用前沿 y + (whiteBottomY - whiteTopY) 的屏幕投影代替即可。
            var sumTopY: CGFloat = 0
            var countTopY = 0
            for midi in Sim3DBackgroundView.lowestMIDI...Sim3DBackgroundView.highestMIDI {
                if Self.isBlack(midi) { continue }
                if let pt = centers[midi] {
                    sumTopY += pt.y
                    countTopY += 1
                }
            }
            let topY: CGFloat = countTopY > 0 ? sumTopY / CGFloat(countTopY) : 0
            // 估算白键正面高度：用同一个白键的"前沿顶面"和"前沿底面"投影差。
            var bottomY: CGFloat = topY
            if let entity = keyEntities[60], let front = keyFrontLocal[60] {
                let frontBottomLocal = SIMD3<Float>(front.x,
                                                    front.y - (whiteTopY - whiteBottomY),
                                                    front.z)
                let frontBottomWorld = entity.convert(position: frontBottomLocal, to: nil)
                if let s = arView.project(frontBottomWorld) {
                    bottomY = CGFloat(s.y)
                }
            }

            alignment.updateProjections(centers: centers,
                                        farPoints: farPoints,
                                        top: topY,
                                        bottom: bottomY,
                                        whiteW: avgWhiteW,
                                        viewSize: arView.bounds.size)
        }

        private static func isBlack(_ midi: UInt8) -> Bool {
            [1, 3, 6, 8, 10].contains(Int(midi) % 12)
        }

        private static func whiteKeyDistance(_ a: UInt8, _ b: UInt8) -> Int {
            let map: [Int] = [0, 0, 1, 1, 2, 3, 3, 4, 4, 5, 5, 6]
            let ai = Int(a) / 12 * 7 + map[Int(a) % 12]
            let bi = Int(b) / 12 * 7 + map[Int(b) % 12]
            return bi - ai
        }
    }

    // MARK: - 场景

    /// 投影所需的所有琴键 entity 索引：MIDI → entity（每帧 project 用）
    struct KeyEntities {
        let byMIDI: [UInt8: Entity]
        /// 每个琴键挂在自己顶面的发光板（UnlitMaterial），用 isEnabled 切显隐
        let glowByMIDI: [UInt8: ModelEntity]
        /// 每键自身 local 系下的"前沿点"（最靠近相机那条边的顶面中点）。
        /// 白键、黑键深度不同，必须各自记录。
        let frontLocalByMIDI: [UInt8: SIMD3<Float>]
        /// 每键自身 local 系下的"远端点"（靠琴体那一侧的顶面中点）
        let farLocalByMIDI: [UInt8: SIMD3<Float>]
        /// 白键顶面世界 y（用于推出判定线屏幕 y）
        let whiteTopY: Float
        /// 白键底面世界 y
        let whiteBottomY: Float
        /// 白键最靠近相机的前沿相对琴键中心 z 的偏移（= whiteD/2）。
        /// 判定线投在前沿而不是中心，能让下落色块"落"在琴键真正会被按下的那条边上。
        let whiteFrontZOffset: Float
    }

    private func installScene(in view: ARView) -> KeyEntities {
        let anchor = AnchorEntity(world: .zero)
        anchor.addChild(buildBackWall())
        anchor.addChild(buildFloorTable())
        anchor.addChild(buildLeftWall())
        anchor.addChild(buildRightWall())
        anchor.addChild(buildKeyLight())
        anchor.addChild(buildFillLight())
        let piano = buildPiano()
        anchor.addChild(piano.root)
        view.scene.addAnchor(anchor)
        return KeyEntities(byMIDI: piano.keys,
                           glowByMIDI: piano.glows,
                           frontLocalByMIDI: piano.frontLocal,
                           farLocalByMIDI: piano.farLocal,
                           whiteTopY: piano.whiteTopY,
                           whiteBottomY: piano.whiteBottomY,
                           whiteFrontZOffset: piano.whiteFrontZOffset)
    }

    // MARK: - 房间

    private func buildBackWall() -> Entity {
        let wall = ModelEntity(
            mesh: .generatePlane(width: 5.0, height: 2.8),
            materials: [SimpleMaterial(
                color: UIColor(red: 0.46, green: 0.32, blue: 0.22, alpha: 1),
                roughness: 0.85,
                isMetallic: false)]
        )
        wall.position = SIMD3(0, 0.9, -1.8)
        return wall
    }

    private func buildFloorTable() -> Entity {
        let woodColor = UIColor(red: 0.32, green: 0.21, blue: 0.13, alpha: 1)
        let top = ModelEntity(
            mesh: .generateBox(size: SIMD3(4.0, 0.04, 2.2),
                               cornerRadius: 0.01),
            materials: [SimpleMaterial(color: woodColor,
                                       roughness: 0.45,
                                       isMetallic: false)]
        )
        top.position = SIMD3(0, -0.18, -0.4)
        return top
    }

    private func buildLeftWall() -> Entity {
        let wall = ModelEntity(
            mesh: .generatePlane(width: 2.4, height: 2.8),
            materials: [SimpleMaterial(
                color: UIColor(red: 0.32, green: 0.22, blue: 0.16, alpha: 1),
                roughness: 0.9,
                isMetallic: false)]
        )
        wall.orientation = simd_quatf(angle: .pi / 2, axis: SIMD3(0, 1, 0))
        wall.position = SIMD3(-2.0, 0.9, -0.7)
        return wall
    }

    private func buildRightWall() -> Entity {
        let wall = ModelEntity(
            mesh: .generatePlane(width: 2.4, height: 2.8),
            materials: [SimpleMaterial(
                color: UIColor(red: 0.32, green: 0.22, blue: 0.16, alpha: 1),
                roughness: 0.9,
                isMetallic: false)]
        )
        wall.orientation = simd_quatf(angle: -.pi / 2, axis: SIMD3(0, 1, 0))
        wall.position = SIMD3(2.0, 0.9, -0.7)
        return wall
    }

    // MARK: - 灯光

    private func buildKeyLight() -> Entity {
        let light = DirectionalLight()
        light.light.intensity = 2800
        light.light.color = UIColor(red: 1.0, green: 0.88, blue: 0.74, alpha: 1)
        light.light.isRealWorldProxy = false
        light.look(at: SIMD3(0, 0, 0),
                   from: SIMD3(0.6, 1.4, 0.6),
                   relativeTo: nil)
        return light
    }

    private func buildFillLight() -> Entity {
        let light = PointLight()
        light.light.intensity = 1100
        light.light.color = UIColor(red: 0.70, green: 0.85, blue: 1.0, alpha: 1)
        light.light.attenuationRadius = 4.0
        light.position = SIMD3(-0.8, 0.8, 0.8)
        return light
    }

    // MARK: - 3D 钢琴：黑色琴体 + 白键 + 黑键 + 谱架，让用户一眼能看见"真琴"

    /// 钢琴构建产物：根节点 + MIDI→琴键 entity 索引 + 白键顶/底世界 y + 前沿 z 偏移
    private struct PianoBuild {
        let root: Entity
        let keys: [UInt8: Entity]
        /// 每个琴键挂在自己顶面的发光板（薄薄一片 plane，UnlitMaterial，初始 isEnabled = false）
        let glows: [UInt8: ModelEntity]
        /// 每键在自身 local 系下的前沿点（顶面、靠近相机那条边的中点）
        let frontLocal: [UInt8: SIMD3<Float>]
        /// 每键在自身 local 系下的远端点（顶面、靠琴体那一侧的中点）
        let farLocal: [UInt8: SIMD3<Float>]
        let whiteTopY: Float
        let whiteBottomY: Float
        let whiteFrontZOffset: Float
    }

    private func buildPiano() -> PianoBuild {
        let pianoRoot = Entity()
        // 整体放在桌面上方一点，相对桌面顶 (-0.18 + 0.02 = -0.16) 起。
        let baseY: Float = -0.16

        // 1. 琴身底座（横长方体）
        let bodyColor = UIColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1)
        let body = ModelEntity(
            mesh: .generateBox(size: SIMD3(1.30, 0.16, 0.34),
                               cornerRadius: 0.012),
            materials: [SimpleMaterial(color: bodyColor,
                                       roughness: 0.35,
                                       isMetallic: false)]
        )
        body.position = SIMD3(0, baseY + 0.08, -0.45)
        pianoRoot.addChild(body)

        // 2. 谱架（直立的黑板）
        let stand = ModelEntity(
            mesh: .generateBox(size: SIMD3(0.95, 0.22, 0.015),
                               cornerRadius: 0.005),
            materials: [SimpleMaterial(color: bodyColor,
                                       roughness: 0.4,
                                       isMetallic: false)]
        )
        stand.position = SIMD3(0, baseY + 0.18 + 0.11, -0.59)
        // 略向后倾
        stand.orientation = simd_quatf(angle: -0.18, axis: SIMD3(1, 0, 0))
        pianoRoot.addChild(stand)

        // 3. 品牌金属条
        let brand = ModelEntity(
            mesh: .generateBox(size: SIMD3(0.95, 0.012, 0.36),
                               cornerRadius: 0.002),
            materials: [SimpleMaterial(color: UIColor(red: 0.85, green: 0.72, blue: 0.45, alpha: 1),
                                       roughness: 0.2,
                                       isMetallic: true)]
        )
        brand.position = SIMD3(0, baseY + 0.165, -0.45)
        pianoRoot.addChild(brand)

        // 4. 白键 —— 用 2 个八度 14 个白键铺成键盘
        //    白键尺寸取自常见数显电子琴：宽 ~23mm、长 ~120mm、厚 ~10mm
        let whiteKeyMaterial = SimpleMaterial(color: UIColor(white: 0.97, alpha: 1),
                                              roughness: 0.35,
                                              isMetallic: false)
        let whiteCount = 14
        // 把琴键放大约 25%，配合更窄的 FOV，14 个白键能横向铺满 iPad 屏幕
        let whiteW: Float = 0.035
        let whiteH: Float = 0.012
        let whiteD: Float = 0.20
        let totalW = whiteW * Float(whiteCount)
        let startX = -totalW / 2 + whiteW / 2
        let whiteCenterY = baseY + 0.16 + whiteH / 2
        let whiteTopY = whiteCenterY + whiteH / 2
        let whiteBottomY = whiteCenterY - whiteH / 2

        // 白键索引 → MIDI（C3 为起点，每八度依次 C D E F G A B）
        let whiteSemitones: [Int] = [0, 2, 4, 5, 7, 9, 11]
        var keyEntities: [UInt8: Entity] = [:]
        var glowEntities: [UInt8: ModelEntity] = [:]
        // 每键 local 系下的前沿（z = +d/2, y = +h/2）/ 远端（z = -d/2, y = +h/2）。
        // entity 自身的 mesh 中心在 local 原点上，所以这两个点就是琴键顶面的两条短边中点。
        var frontLocal: [UInt8: SIMD3<Float>] = [:]
        var farLocal: [UInt8: SIMD3<Float>] = [:]

        for i in 0..<whiteCount {
            let key = ModelEntity(
                mesh: .generateBox(size: SIMD3(whiteW * 0.95, whiteH, whiteD),
                                   cornerRadius: 0.002),
                materials: [whiteKeyMaterial]
            )
            let x = startX + Float(i) * whiteW
            key.position = SIMD3(x, whiteCenterY, -0.32)
            pianoRoot.addChild(key)
            // 给白键挂一个"发光薄片"——一片水平的 plane 紧贴琴键顶面，
            // UnlitMaterial 不被场景光照影响，颜色清晰可见
            let glow = makeKeyGlow(width: whiteW * 0.92,
                                   depth: whiteD * 0.96,
                                   topY: whiteH / 2 + 0.0015)
            key.addChild(glow)

            let octave = i / 7
            let pc = whiteSemitones[i % 7]
            let midi = UInt8(Int(Sim3DBackgroundView.lowestMIDI) + octave * 12 + pc)
            keyEntities[midi] = key
            glowEntities[midi] = glow
            // 白键 local 前沿：z = +whiteD/2（朝相机），顶面 y = +whiteH/2
            frontLocal[midi] = SIMD3(0, whiteH / 2, whiteD / 2)
            farLocal[midi] = SIMD3(0, whiteH / 2, -whiteD / 2)
        }

        // 5. 黑键 —— 每八度的黑键序号（基于白键索引）：1, 2, 4, 5, 6
        let blackKeyMaterial = SimpleMaterial(color: UIColor(white: 0.04, alpha: 1),
                                              roughness: 0.25,
                                              isMetallic: false)
        // (白键位置, 对应黑键相对该八度 C 的半音偏移)
        let blackPositions: [(whiteIndex: Int, semitone: Int)] = [
            (1, 1),   // C#
            (2, 3),   // D#
            (4, 6),   // F#
            (5, 8),   // G#
            (6, 10)   // A#
        ]
        let blackW = whiteW * 0.58
        let blackH = whiteH * 1.8
        let blackD = whiteD * 0.62
        let blackCenterY = baseY + 0.16 + blackH / 2

        for octave in 0..<2 {
            for (idx, semitone) in blackPositions {
                let whiteIndex = octave * 7 + idx
                // 黑键放在两白键之间：白键 i 和 i-1 的交界处
                let x = startX + Float(whiteIndex) * whiteW - whiteW / 2
                let black = ModelEntity(
                    mesh: .generateBox(size: SIMD3(blackW, blackH, blackD),
                                       cornerRadius: 0.002),
                    materials: [blackKeyMaterial]
                )
                black.position = SIMD3(x,
                                       blackCenterY,
                                       -0.32 - (whiteD - blackD) / 2)
                pianoRoot.addChild(black)
                let glow = makeKeyGlow(width: blackW * 0.95,
                                       depth: blackD * 0.95,
                                       topY: blackH / 2 + 0.0015)
                black.addChild(glow)
                let midi = UInt8(Int(Sim3DBackgroundView.lowestMIDI) + octave * 12 + semitone)
                keyEntities[midi] = black
                glowEntities[midi] = glow
                // 黑键 local 前沿：z = +blackD/2，顶面 y = +blackH/2
                frontLocal[midi] = SIMD3(0, blackH / 2, blackD / 2)
                farLocal[midi] = SIMD3(0, blackH / 2, -blackD / 2)
            }
        }

        // 6. 琴壳前面板 —— 从琴键前沿朝玩家一侧延伸的键床琴壳，
        //    顶面与白键底面齐平（y=0），填掉相机俯视时键盘前方那段裸露桌面，
        //    同时还原真实电子琴"键床前缘"的结构。纯装饰，不参与投影/判定。
        let frontPanel = ModelEntity(
            mesh: .generateBox(size: SIMD3(1.34, 0.16, 0.34),
                               cornerRadius: 0.012),
            materials: [SimpleMaterial(color: bodyColor,
                                       roughness: 0.35,
                                       isMetallic: false)]
        )
        // 顶面 y=0（= 白键底面），向相机方向（+z）伸到 z≈+0.10，盖住键前空桌面
        frontPanel.position = SIMD3(0, baseY + 0.08, -0.07)
        pianoRoot.addChild(frontPanel)

        // 键唇高光条：琴壳与琴键交界处压一条窄金属条，让前面板和键盘有清晰分界
        let keySlip = ModelEntity(
            mesh: .generateBox(size: SIMD3(1.30, 0.006, 0.02),
                               cornerRadius: 0.002),
            materials: [SimpleMaterial(color: UIColor(red: 0.85, green: 0.72, blue: 0.45, alpha: 1),
                                       roughness: 0.2,
                                       isMetallic: true)]
        )
        keySlip.position = SIMD3(0, 0.003, -0.225)
        pianoRoot.addChild(keySlip)

        // 整个钢琴略向前倾，方便相机斜俯视看到键盘和谱架
        pianoRoot.orientation = simd_quatf(angle: 0.06, axis: SIMD3(1, 0, 0))
        return PianoBuild(root: pianoRoot,
                          keys: keyEntities,
                          glows: glowEntities,
                          frontLocal: frontLocal,
                          farLocal: farLocal,
                          whiteTopY: whiteTopY,
                          whiteBottomY: whiteBottomY,
                          whiteFrontZOffset: whiteD / 2)
    }

    /// 生成贴在琴键顶面的发光薄片。
    /// 用 .generateBox 而不是 .generatePlane：plane 只有一面可见，从下方往上看时会消失；
    /// 一层 0.3mm 厚的薄盒子从任何角度都能看到。
    private func makeKeyGlow(width: Float, depth: Float, topY: Float) -> ModelEntity {
        var mat = UnlitMaterial(color: .white)
        mat.blending = .transparent(opacity: .init(floatLiteral: 0))
        let glow = ModelEntity(
            mesh: .generateBox(size: SIMD3(width, 0.0006, depth),
                               cornerRadius: 0.001),
            materials: [mat]
        )
        glow.position = SIMD3(0, topY, 0)
        glow.isEnabled = false
        return glow
    }
}

// MARK: - ARView 尺寸上报

/// ARView 的 bounds 变化（首次 layout、旋转、sheet 弹出/收起等）时立刻回调，
/// 让 Coordinator 在同一帧把 screenCenters/viewSize 同步到 ARSimAlignment，
/// 而不是等下一个 CADisplayLink tick。
private final class SizeReportingARView: ARView {
    var onLayoutChange: (() -> Void)?
    private var lastReportedSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 1, size.height > 1, size != lastReportedSize else { return }
        lastReportedSize = size
        onLayoutChange?()
    }
}
