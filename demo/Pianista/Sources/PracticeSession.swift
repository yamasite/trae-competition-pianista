import Foundation
import Combine
import QuartzCore

/// 拍号
struct TimeSignature {
    let numerator: Int     // 每小节多少拍
    let denominator: Int   // 一拍是几分音符（4 = 四分音符）

    static let fourFour = TimeSignature(numerator: 4, denominator: 4)
    static let threeFour = TimeSignature(numerator: 3, denominator: 4)
    static let sixEight = TimeSignature(numerator: 6, denominator: 8)
}

/// 谱面音符。时间以"拍"为单位，与 BPM 解耦——这样改速度无需重写谱面。
struct ChartNote: Identifiable {
    let id = UUID()
    let beat: Double          // 起始拍（曲首为 0）
    let durationBeats: Double // 时值，单位拍。0.25 = 十六分音符，1 = 四分音符，2 = 二分音符
    let midi: UInt8           // MIDI 音高
    var judged: Judgement?
    /// 长音的持续判定：用户按下时刻（相对曲首秒数），nil = 未按
    var heldFrom: TimeInterval?
    /// 长音的松开时刻，nil = 仍在按 / 未按
    var releasedAt: TimeInterval?
    /// 长音持续判定的最终结果（覆盖 judged 的展示色）
    var holdResult: HoldResult?
}

enum Judgement: String {
    case perfect, good, miss
}

/// 长音的持续质量
enum HoldResult: String {
    case held       // 持续完整
    case tooShort   // 提前松手
}

struct KeyHit {
    let midi: UInt8
    let timestamp: TimeInterval
    let isOn: Bool   // true = Note On；false = Note Off
}

@MainActor
final class PracticeSession: ObservableObject {

    // MARK: - 公开状态
    @Published private(set) var notes: [ChartNote] = []
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var currentBeat: Double = 0
    @Published private(set) var combo: Int = 0
    @Published private(set) var maxCombo: Int = 0
    @Published private(set) var score: Int = 0
    @Published private(set) var lastJudgement: Judgement?
    @Published private(set) var lastJudgedAt: TimeInterval = 0
    @Published private(set) var perfectCount = 0
    @Published private(set) var goodCount = 0
    @Published private(set) var missCount = 0
    @Published private(set) var midiConnected = false
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var isFinished: Bool = false
    @Published var metronomeEnabled: Bool = true

    // MARK: - 节奏参数（随曲目变化）
    @Published var bpm: Double = 100
    @Published private(set) var timeSignature: TimeSignature = .fourFour
    @Published private(set) var lanes: [UInt8] = [60, 62, 64, 65, 67]
    @Published private(set) var currentSong: Song = SongLibrary.twinkle
    let leadInBeats: Double = 2.0            // 起始静默 = 2 拍
    let noteFallBeats: Double = 4.0          // 音符从顶端落到判定线 = 4 拍
    let perfectWindow: TimeInterval = 0.08
    let goodWindow: TimeInterval = 0.18
    /// 长音的最小持续比例：实际持续时间 < 目标时值 * 此比例 → tooShort
    let holdMinimumRatio: Double = 0.6

    var secondsPerBeat: TimeInterval { 60.0 / bpm }
    var noteFallDuration: TimeInterval { noteFallBeats * secondsPerBeat }

    func beatsToSeconds(_ beats: Double) -> TimeInterval { beats * secondsPerBeat }

    // MARK: - 内部
    private var startMediaTime: TimeInterval = 0
    private var pausedAtElapsed: TimeInterval = 0
    private var clockRunning = false
    private var displayLink: CADisplayLink?
    private var midi: MIDIInput?
    private let metronome = Metronome()
    private let synth = PianoSynth()
    @Published var soundEnabled: Bool = true
    private var lastTickedBeatIndex: Int = -1

    init() { loadChart() }

    // MARK: - 生命周期

    func start() {
        elapsed = 0
        currentBeat = 0
        combo = 0
        maxCombo = 0
        score = 0
        perfectCount = 0
        goodCount = 0
        missCount = 0
        lastJudgement = nil
        clockRunning = false
        pausedAtElapsed = 0
        lastTickedBeatIndex = -1
        loadChart()

        let link = CADisplayLink(target: DisplayLinkProxy(handler: { [weak self] in
            self?.tick()
        }), selector: #selector(DisplayLinkProxy.fire))
        link.add(to: .main, forMode: .common)
        displayLink = link

        midi = MIDIInput { [weak self] hit in
            Task { @MainActor in self?.handleHit(hit) }
        } onConnectionChanged: { [weak self] connected in
            Task { @MainActor in self?.midiConnected = connected }
        }
        try? midi?.start()
        metronome.prepare()
        synth.prepare()
    }

    /// 校准完成后由外部调用，启动谱面时钟。再次调用时从暂停点继续。
    func startChartClock() {
        guard !clockRunning else { return }
        if isFinished {
            // 曲已结束后再按播放 = 从头开始
            resetProgress()
        }
        if pausedAtElapsed > 0 {
            startMediaTime = CACurrentMediaTime() - pausedAtElapsed
            pausedAtElapsed = 0
        } else {
            startMediaTime = CACurrentMediaTime()
        }
        clockRunning = true
        isPlaying = true
        isFinished = false
    }

    func pauseChartClock() {
        guard clockRunning else { return }
        pausedAtElapsed = elapsed
        clockRunning = false
        isPlaying = false
    }

    /// 用户主动按"停止"：重置进度（不卸载 MIDI / DisplayLink）
    func resetProgress() {
        clockRunning = false
        isPlaying = false
        isFinished = false
        pausedAtElapsed = 0
        elapsed = 0
        currentBeat = 0
        combo = 0
        maxCombo = 0
        score = 0
        perfectCount = 0
        goodCount = 0
        missCount = 0
        lastJudgement = nil
        lastTickedBeatIndex = -1
        notes = currentSong.makeNotes()
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        midi?.stop()
        midi = nil
        metronome.tearDown()
        synth.tearDown()
        clockRunning = false
    }

    // MARK: - 主循环

    private func tick() {
        guard clockRunning else { return }
        elapsed = CACurrentMediaTime() - startMediaTime
        currentBeat = elapsed / secondsPerBeat

        // 节拍器：跨过整数拍时发声
        let nowBeatIndex = Int(floor(currentBeat))
        if nowBeatIndex > lastTickedBeatIndex {
            lastTickedBeatIndex = nowBeatIndex
            if metronomeEnabled && currentBeat >= 0 {
                let isDownbeat = nowBeatIndex % timeSignature.numerator == 0
                metronome.tick(accented: isDownbeat)
            }
        }

        // 超时漏判 + 长音超时收尾
        for index in notes.indices where notes[index].judged == nil {
            let dt = elapsed - beatsToSeconds(notes[index].beat + leadInBeats)
            if dt > goodWindow {
                notes[index].judged = .miss
                missCount += 1
                combo = 0
                lastJudgement = .miss
                lastJudgedAt = elapsed
            }
        }
        // 已经按下、未松开、超过预期时值 + 0.4s → 视为持续完整
        for index in notes.indices {
            guard let held = notes[index].heldFrom,
                  notes[index].releasedAt == nil,
                  notes[index].holdResult == nil else { continue }
            let elapsedHold = (elapsed) - (held)
            let target = beatsToSeconds(notes[index].durationBeats)
            if elapsedHold >= target + 0.4 {
                notes[index].holdResult = .held
            }
        }

        // 曲终检测：最后一个音判定窗口已过 1.5s → 自动收尾
        if let last = notes.last {
            let lastHitTime = beatsToSeconds(last.beat + last.durationBeats + leadInBeats)
            let allJudged = notes.allSatisfy { $0.judged != nil }
            if allJudged && elapsed > lastHitTime + 1.5 {
                finishSong()
            }
        }
    }

    /// 曲终：停止时钟、保留进度与统计、置 isFinished
    private func finishSong() {
        clockRunning = false
        isPlaying = false
        isFinished = true
        pausedAtElapsed = 0
    }

    // MARK: - 手动按键（屏幕模拟键：模拟一次"按住目标时值"的完整 on+off）

    func simulatePress(lane: Int) {
        guard clockRunning, lanes.indices.contains(lane) else { return }
        let midi = lanes[lane]
        let onTime = CACurrentMediaTime()
        handleHit(KeyHit(midi: midi, timestamp: onTime, isOn: true))

        // 找到刚刚被命中的音符（它有 heldFrom），按其目标时值后释放；否则给个默认 0.3s
        let targetSec: TimeInterval
        if let note = notes.last(where: { $0.midi == midi && $0.heldFrom != nil && $0.releasedAt == nil }) {
            targetSec = beatsToSeconds(note.durationBeats)
        } else {
            targetSec = 0.3
        }
        let captureMidi = midi
        DispatchQueue.main.asyncAfter(deadline: .now() + targetSec) { [weak self] in
            guard let self else { return }
            self.handleHit(KeyHit(midi: captureMidi,
                                  timestamp: CACurrentMediaTime(),
                                  isOn: false))
        }
    }

    /// 模拟器场景的真实按下（按住期间持续保持，靠 pressLaneOff 释放）
    func pressLaneOn(_ lane: Int) {
        guard clockRunning, lanes.indices.contains(lane) else { return }
        handleHit(KeyHit(midi: lanes[lane],
                         timestamp: CACurrentMediaTime(),
                         isOn: true))
    }

    func pressLaneOff(_ lane: Int) {
        guard clockRunning, lanes.indices.contains(lane) else { return }
        handleHit(KeyHit(midi: lanes[lane],
                         timestamp: CACurrentMediaTime(),
                         isOn: false))
    }

    private func handleHit(_ hit: KeyHit) {
        guard clockRunning else { return }
        let nowSeconds = hit.timestamp - startMediaTime

        if hit.isOn {
            if soundEnabled { synth.noteOn(midi: hit.midi) }
            handleNoteOn(midi: hit.midi, nowSeconds: nowSeconds)
        } else {
            if soundEnabled { synth.noteOff(midi: hit.midi) }
            handleNoteOff(midi: hit.midi, nowSeconds: nowSeconds)
        }
    }

    /// 外部直接发声（不参与判定）：模拟模式下"漫无目的乱按"也能听到声音
    func playSoundOnly(midi: UInt8) {
        guard soundEnabled else { return }
        synth.noteOn(midi: midi)
    }

    private func handleNoteOn(midi: UInt8, nowSeconds: TimeInterval) {
        let candidate = notes.enumerated()
            .filter { $0.element.judged == nil && $0.element.midi == midi }
            .min(by: {
                abs(beatsToSeconds($0.element.beat + leadInBeats) - nowSeconds)
                < abs(beatsToSeconds($1.element.beat + leadInBeats) - nowSeconds)
            })

        guard let (idx, note) = candidate else { return }
        let targetSeconds = beatsToSeconds(note.beat + leadInBeats)
        let delta = abs(targetSeconds - nowSeconds)
        guard delta <= goodWindow else { return }

        let judgement: Judgement = delta <= perfectWindow ? .perfect : .good
        notes[idx].judged = judgement
        notes[idx].heldFrom = nowSeconds

        switch judgement {
        case .perfect:
            perfectCount += 1
            combo += 1
            score += 300 + min(combo, 50) * 4
        case .good:
            goodCount += 1
            combo += 1
            score += 150 + min(combo, 50) * 2
        case .miss:
            break
        }
        maxCombo = max(maxCombo, combo)
        lastJudgement = judgement
        lastJudgedAt = elapsed
    }

    /// Note Off：找到当前正按住、音高匹配的那个音，结算持续时长
    private func handleNoteOff(midi: UInt8, nowSeconds: TimeInterval) {
        guard let idx = notes.firstIndex(where: {
            $0.midi == midi && $0.heldFrom != nil && $0.releasedAt == nil
        }) else { return }
        notes[idx].releasedAt = nowSeconds
        finalizeHold(at: idx, releasedAt: nowSeconds)
    }

    /// 收尾长音：根据持续时长 vs 目标时值，标记 held / tooShort
    private func finalizeHold(at index: Int, releasedAt: TimeInterval) {
        guard let held = notes[index].heldFrom else { return }
        let actualSeconds = releasedAt - held
        let targetSeconds = beatsToSeconds(notes[index].durationBeats)
        let ratio = actualSeconds / targetSeconds
        if ratio < holdMinimumRatio {
            notes[index].holdResult = .tooShort
            // 提前松手 → 降级：原 Perfect → Good，扣回连击
            if notes[index].judged == .perfect {
                notes[index].judged = .good
                perfectCount = max(0, perfectCount - 1)
                goodCount += 1
            }
        } else {
            notes[index].holdResult = .held
        }
    }

    // MARK: - 谱面：由当前 Song 装载

    func selectSong(_ song: Song) {
        let wasPlaying = isPlaying
        currentSong = song
        bpm = song.bpm
        timeSignature = song.timeSignature
        lanes = song.lanes
        notes = song.makeNotes()
        // 切歌即重置进度
        elapsed = 0
        currentBeat = 0
        combo = 0
        maxCombo = 0
        score = 0
        perfectCount = 0
        goodCount = 0
        missCount = 0
        lastJudgement = nil
        clockRunning = false
        isPlaying = false
        isFinished = false
        pausedAtElapsed = 0
        lastTickedBeatIndex = -1
        // 之前在播 → 立即从头开始新曲目
        if wasPlaying {
            startChartClock()
        }
    }

    private func loadChart() {
        selectSong(currentSong)
    }

    // MARK: - 派生数据

    /// 给 AR / HUD 用：当前可见音符 + 0~1 落地进度 + 时值的"视觉长度"（占满 fall 区间的比例）
    func visibleNotes() -> [(note: ChartNote, progress: Double, lane: Int, lengthRatio: Double)] {
        let now = elapsed
        return notes.compactMap { note in
            let hitSeconds = beatsToSeconds(note.beat + leadInBeats)
            guard note.judged == nil || (now - hitSeconds) < 0.4 else { return nil }
            let timeToHit = hitSeconds - now
            guard timeToHit < noteFallDuration && timeToHit > -0.4 else { return nil }
            let progress = 1.0 - (timeToHit / noteFallDuration)
            guard let lane = lanes.firstIndex(of: note.midi) else { return nil }
            // 时值视觉长度：四分音符占 1 拍，相对 fall 总长 noteFallBeats 拍
            let lengthRatio = min(1.0, note.durationBeats / noteFallBeats)
            return (note, progress, lane, lengthRatio)
        }
    }

    /// 用 0..numerator-1 表示当前在小节内的拍位（小节内进度）
    var beatInMeasure: Double {
        let n = Double(timeSignature.numerator)
        let b = currentBeat - leadInBeats
        if b < 0 { return 0 }
        return b.truncatingRemainder(dividingBy: n)
    }
}

private final class DisplayLinkProxy {
    let handler: () -> Void
    init(handler: @escaping () -> Void) { self.handler = handler }
    @objc func fire() { handler() }
}
