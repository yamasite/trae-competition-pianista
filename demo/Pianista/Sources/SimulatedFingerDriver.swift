import Foundation
import SwiftUI
import Combine
import simd

#if DEBUG

/// 模拟器上验证 FingerTracker 按压/释放逻辑用的"假数据驱动器"。
///
/// 它不依赖 ARKit / Vision / 真实 KeyboardLayout：直接构造一串逐帧的
/// `[FingerObservation?]`，按固定帧率喂给 `FingerTracker.ingestSimulated(slots:)`，
/// 同时把 onPress / onRelease 事件记录成日志，供调试面板实时显示。
///
/// 覆盖四个场景：
///   1. 基础按下 → 释放：单指从高处压到接触阈值再抬起
///   2. 滑键切换：贴着琴面横向滑动，命中的 MIDI 中途改变
///   3. 丢帧容忍：按住期间故意丢几帧（confidence=0 / nil），验证 5 帧内不误判 release
///   4. 多指同时：左右手多指各按不同键
@MainActor
final class SimulatedFingerDriver: ObservableObject {

    enum Scenario: String, CaseIterable, Identifiable {
        case basicPressRelease = "基础按下→释放"
        case slideSwitch       = "滑键切换"
        case dropoutTolerance  = "丢帧容忍"
        case multiFinger       = "多指同时"
        var id: String { rawValue }
    }

    struct LogEntry: Identifiable {
        let id = UUID()
        let frame: Int
        let kind: Kind
        let midi: UInt8
        let slot: Int
        enum Kind: String { case press = "PRESS", release = "RELEASE" }

        var text: String {
            "f\(frame)  \(kind.rawValue)  \(midiNoteName(midi))  slot\(slot)"
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var currentFrame = 0
    @Published private(set) var totalFrames = 0
    @Published private(set) var log: [LogEntry] = []
    @Published private(set) var lastSummary: String?

    /// 帧率：15fps ≈ 真实抽帧节流后的频率
    private let frameInterval: TimeInterval = 1.0 / 15.0
    private var timer: AnyCancellable?
    private var frames: [[FingerObservation?]] = []
    private weak var tracker: FingerTracker?

    func attach(to tracker: FingerTracker) {
        self.tracker = tracker
    }

    func run(_ scenario: Scenario) {
        guard let tracker else { return }
        stop()
        tracker.reset()
        log.removeAll()
        lastSummary = nil

        // 挂事件钩子（保留原回调，结束后还原）
        let savedPress = tracker.onPress
        let savedRelease = tracker.onRelease
        tracker.onPress = { [weak self] midi, slot in
            savedPress?(midi, slot)
            self?.append(.press, midi: midi, slot: slot)
        }
        tracker.onRelease = { [weak self] midi, slot in
            savedRelease?(midi, slot)
            self?.append(.release, midi: midi, slot: slot)
        }
        restorePress = savedPress
        restoreRelease = savedRelease

        frames = Self.makeFrames(for: scenario)
        totalFrames = frames.count
        currentFrame = 0
        isRunning = true

        timer = Timer.publish(every: frameInterval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.step() }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        isRunning = false
        // 还原回调
        if let tracker {
            tracker.onPress = restorePress
            tracker.onRelease = restoreRelease
        }
        restorePress = nil
        restoreRelease = nil
    }

    private var restorePress: ((UInt8, Int) -> Void)?
    private var restoreRelease: ((UInt8, Int) -> Void)?

    private func step() {
        guard let tracker, currentFrame < frames.count else {
            finish()
            return
        }
        tracker.ingestSimulated(slots: frames[currentFrame])
        currentFrame += 1
        if currentFrame >= frames.count {
            finish()
        }
    }

    private func finish() {
        timer?.cancel()
        timer = nil
        isRunning = false
        let presses = log.filter { $0.kind == .press }.count
        let releases = log.filter { $0.kind == .release }.count
        lastSummary = "完成 · PRESS \(presses) · RELEASE \(releases)"
        if let tracker {
            tracker.onPress = restorePress
            tracker.onRelease = restoreRelease
        }
    }

    private func append(_ kind: LogEntry.Kind, midi: UInt8, slot: Int) {
        log.append(LogEntry(frame: currentFrame, kind: kind, midi: midi, slot: slot))
    }

    // MARK: - 场景帧构造

    private static func makeFrames(for scenario: Scenario) -> [[FingerObservation?]] {
        switch scenario {
        case .basicPressRelease: return basicFrames()
        case .slideSwitch:       return slideFrames()
        case .dropoutTolerance:  return dropoutFrames()
        case .multiFinger:       return multiFingerFrames()
        }
    }

    /// 高度从 4cm 缓降到 0.5cm（按下），保持几帧，再抬到 4cm（松开）。
    private static func basicFrames() -> [[FingerObservation?]] {
        let midi: UInt8 = 60                       // C4
        let descend: [Float] = [0.040, 0.030, 0.020, 0.010, 0.006, 0.005]
        let hold: [Float]    = [0.005, 0.005, 0.005, 0.005]
        let ascend: [Float]  = [0.012, 0.020, 0.030, 0.040]
        return (descend + hold + ascend).map { h in
            oneSlot(obs(slot: 5, midi: midi, lateral: 0.30, depth: 0.05, height: h))
        }
    }

    /// 贴着琴面（height 恒定 0.005），lateral 从 C4 区滑到 D4 区，命中 MIDI 中途切换。
    private static func slideFrames() -> [[FingerObservation?]] {
        // lateral 0.30→0.45，假设白键间距 ~0.023m，midi 在中点附近翻转
        let laterals: [Float] = stride(from: 0.30, through: 0.46, by: 0.02).map { $0 }
        return laterals.map { lat in
            let midi: UInt8 = lat < 0.39 ? 60 : 62   // C4 → D4
            return oneSlot(obs(slot: 5, midi: midi, lateral: lat, depth: 0.05, height: 0.005))
        }
    }

    /// 按下后保持，但第 4~6 帧故意"丢失"（nil），验证 5 帧容忍内不误判 release。
    private static func dropoutFrames() -> [[FingerObservation?]] {
        let midi: UInt8 = 64                        // E4
        var heights: [Float?] = [0.030, 0.010, 0.005, 0.005]  // 按下
        heights += [nil, nil, nil]                            // 丢 3 帧（<5，应保持 hold）
        heights += [0.005, 0.005]                             // 回来，仍按住
        heights += [0.020, 0.040]                             // 抬起 → release
        return heights.map { h -> [FingerObservation?] in
            guard let h else { return Array(repeating: nil, count: 10) }
            return oneSlot(obs(slot: 5, midi: midi, lateral: 0.30, depth: 0.05, height: h))
        }
    }

    /// 左手食指按 C4(slot 1)、右手食指按 G4(slot 6)，同时按下→保持→同时抬起。
    private static func multiFingerFrames() -> [[FingerObservation?]] {
        let descend: [Float] = [0.030, 0.010, 0.005]
        let hold: [Float]    = [0.005, 0.005, 0.005]
        let ascend: [Float]  = [0.020, 0.040]
        return (descend + hold + ascend).map { h in
            var s = Array<FingerObservation?>(repeating: nil, count: 10)
            s[1] = obs(slot: 1, midi: 60, lateral: 0.25, depth: 0.05, height: h)   // 左食 C4
            s[6] = obs(slot: 6, midi: 67, lateral: 0.55, depth: 0.05, height: h)   // 右食 G4
            return s
        }
    }

    // MARK: - 构造辅助

    /// 把单个观测放到它自己的 slot 位置，其余为 nil。
    private static func oneSlot(_ o: FingerObservation) -> [FingerObservation?] {
        var s = Array<FingerObservation?>(repeating: nil, count: 10)
        s[o.slot] = o
        return s
    }

    /// 构造一个 FingerObservation。屏幕坐标按 lateral/height 粗略映射，方便面板可视化。
    private static func obs(slot: Int,
                            midi: UInt8?,
                            lateral: Float,
                            depth: Float,
                            height: Float) -> FingerObservation {
        let local = KeyboardLayout.LocalPoint(lateral: lateral, depth: depth, height: height)
        // 屏幕坐标：lateral 0..0.8 → x 60..360；height 0..0.05 → y 520..360（越低越接近琴面）
        let x = 60 + CGFloat(lateral / 0.8) * 300
        let y = 520 - CGFloat(min(height, 0.05) / 0.05) * 160
        let hand: Handedness = slot < 5 ? .left : .right
        let kind = FingerKind(rawValue: slot % 5) ?? .index
        return FingerObservation(
            slot: slot,
            handedness: hand,
            fingerKind: kind,
            screenPoint: CGPoint(x: x, y: y),
            worldPoint: SIMD3<Float>(lateral, height, depth),
            local: local,
            midi: midi,
            confidence: 0.9
        )
    }
}

/// 顶层（nonisolated）音名工具，供日志在任意上下文使用。
func midiNoteName(_ midi: UInt8) -> String {
    let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    let octave = Int(midi) / 12 - 1
    return "\(names[Int(midi) % 12])\(octave)"
}

// MARK: - 调试面板视图

/// 浮在 SimulatorView 之上的调试面板（仅 DEBUG）：选场景、播放、看指尖动画与事件日志。
struct FingerTrackerDebugPanel: View {
    @ObservedObject var driver: SimulatedFingerDriver
    @ObservedObject var fingerTracker: FingerTracker
    @State private var scenario: SimulatedFingerDriver.Scenario = .basicPressRelease

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "hand.point.up.braille.fill")
                Text("FingerTracker 调试")
                    .font(.system(size: 14, weight: .heavy, design: .rounded))
                Spacer()
                if driver.isRunning {
                    Text("f\(driver.currentFrame)/\(driver.totalFrames)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.cyan)
                }
            }
            .foregroundStyle(.white)

            Picker("场景", selection: $scenario) {
                ForEach(SimulatedFingerDriver.Scenario.allCases) { sc in
                    Text(sc.rawValue).tag(sc)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 10) {
                Button {
                    driver.run(scenario)
                } label: {
                    Label(driver.isRunning ? "运行中…" : "播放", systemImage: "play.fill")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.tint, in: Capsule())
                        .foregroundStyle(.white)
                }
                .disabled(driver.isRunning)

                Button {
                    driver.stop()
                    fingerTracker.reset()
                } label: {
                    Label("停止", systemImage: "stop.fill")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.thinMaterial, in: Capsule())
                        .foregroundStyle(.white)
                }
            }

            if let summary = driver.lastSummary {
                Text(summary)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.green)
            }

            Divider().background(.white.opacity(0.2))

            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(driver.log.reversed()) { entry in
                        Text(entry.text)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(entry.kind == .press ? .green : .orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 120)
        }
        .padding(14)
        .frame(width: 320)
        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.18)))
        .onAppear { driver.attach(to: fingerTracker) }
        .onDisappear { driver.stop() }
    }
}

#endif
