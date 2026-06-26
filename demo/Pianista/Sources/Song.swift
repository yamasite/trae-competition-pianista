import Foundation

enum Difficulty: String, CaseIterable, Identifiable {
    case easy = "低难度"
    case medium = "中难度"
    case hard = "高难度"
    var id: String { rawValue }

    var color: String {
        switch self {
        case .easy: return "🟢"
        case .medium: return "🟡"
        case .hard: return "🔴"
        }
    }
}

/// 谱面定义。和 BPM 完全解耦，时值以"拍"为单位。
struct Song: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String
    let difficulty: Difficulty
    let bpm: Double
    let timeSignature: TimeSignature
    let lanes: [UInt8]
    let pattern: [Step]
    /// 显式音符列表（用于 MIDI 导入：音符可能同时响起 / 不顺序排列）。
    /// 若提供，makeNotes 直接返回它；否则按 pattern 串联生成。
    let explicitNotes: [ChartNote]?
    /// 标记 MIDI 导入的曲目，UI 可加个 📁 emoji
    let isImported: Bool

    struct Step {
        let pitch: UInt8
        let duration: Double   // 单位拍。0.25 = 十六分，0.5 = 八分，1 = 四分，2 = 二分
    }

    init(title: String,
         subtitle: String,
         difficulty: Difficulty,
         bpm: Double,
         timeSignature: TimeSignature,
         lanes: [UInt8],
         pattern: [Step] = [],
         explicitNotes: [ChartNote]? = nil,
         isImported: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.difficulty = difficulty
        self.bpm = bpm
        self.timeSignature = timeSignature
        self.lanes = lanes
        self.pattern = pattern
        self.explicitNotes = explicitNotes
        self.isImported = isImported
    }

    func makeNotes() -> [ChartNote] {
        if let explicit = explicitNotes {
            return explicit
        }
        var cursor: Double = 0
        return pattern.map { step in
            let n = ChartNote(beat: cursor, durationBeats: step.duration, midi: step.pitch)
            cursor += step.duration
            return n
        }
    }
}

enum SongLibrary {

    // MARK: - 低难度

    /// 小星星：完整 ABA 三段（24 小节）。
    /// A: C C G G A A G | F F E E D D C
    /// B: G G F F E E D | G G F F E E D
    /// A 再现
    static let twinkle = Song(
        title: "小星星",
        subtitle: "Twinkle Twinkle Little Star",
        difficulty: .easy,
        bpm: 100,
        timeSignature: .fourFour,
        lanes: [60, 62, 64, 65, 67, 69],   // C D E F G A
        pattern: [
            // A 段
            .init(pitch: 60, duration: 1), .init(pitch: 60, duration: 1),
            .init(pitch: 67, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 69, duration: 1), .init(pitch: 69, duration: 1),
            .init(pitch: 67, duration: 2),
            .init(pitch: 65, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 62, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 60, duration: 2),
            // B 段（"一闪一闪亮晶晶"对应的 G F E D 句）
            .init(pitch: 67, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 65, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 62, duration: 2),
            .init(pitch: 67, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 65, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 62, duration: 2),
            // A' 再现
            .init(pitch: 60, duration: 1), .init(pitch: 60, duration: 1),
            .init(pitch: 67, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 69, duration: 1), .init(pitch: 69, duration: 1),
            .init(pitch: 67, duration: 2),
            .init(pitch: 65, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 62, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 60, duration: 4)
        ]
    )

    /// 玛丽有只小羊羔：完整 4 段 + 反复（共 8 句）。
    static let maryLamb = Song(
        title: "玛丽有只小羊羔",
        subtitle: "Mary Had a Little Lamb",
        difficulty: .easy,
        bpm: 110,
        timeSignature: .fourFour,
        lanes: [60, 62, 64, 67],   // C D E G
        pattern: [
            // === 第 1 节：Mary had a little lamb ===
            // 句 1：E D C D E E E —
            .init(pitch: 64, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 60, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 2),
            // 句 2：D D D — E G G —
            .init(pitch: 62, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 62, duration: 2),
            .init(pitch: 64, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 67, duration: 2),
            // 句 3：E D C D E E E E
            .init(pitch: 64, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 60, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            // 句 4：D D E D C —
            .init(pitch: 62, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 60, duration: 4),

            // === 第 2 节：反复 ===
            .init(pitch: 64, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 60, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 2),
            .init(pitch: 62, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 60, duration: 4)
        ]
    )

    /// 铃儿响叮当：副歌"Jingle bells, jingle bells, jingle all the way"段落。
    /// 只保留主旋律，规避原 MIDI 里的和声/伴奏；4 个白键 + 1 个常用音 C5。
    static let jingleBells = Song(
        title: "铃儿响叮当",
        subtitle: "Jingle Bells · J. Pierpont",
        difficulty: .easy,
        bpm: 120,
        timeSignature: .fourFour,
        lanes: [60, 62, 64, 65, 67, 72],   // C D E F G + C5
        pattern: [
            // 句 1：Jingle bells, jingle bells, jingle all the way
            // E E E —  E E E —  E G C D E —
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 2),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 2),
            .init(pitch: 64, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 60, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 64, duration: 4),

            // 句 2：Oh what fun it is to ride in a one-horse open sleigh
            // F F F F  F E E E  E D D E  D — G —
            .init(pitch: 65, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 65, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 65, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 62, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 62, duration: 2), .init(pitch: 67, duration: 2),

            // 句 3：副歌反复
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 2),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 2),
            .init(pitch: 64, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 60, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 64, duration: 4),

            // 句 4：F F F F F E E E G G F D C —
            .init(pitch: 65, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 65, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 65, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 67, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 65, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 60, duration: 4)
        ]
    )

    /// 欢乐颂：完整 A 段（贝多芬第九 · 第四乐章主题，16 小节）。
    /// 包含原版的「反复 + 结尾下行」结构。
    static let odeToJoy = Song(
        title: "欢乐颂",
        subtitle: "Ode to Joy · Beethoven 9",
        difficulty: .medium,
        bpm: 120,
        timeSignature: .fourFour,
        lanes: [60, 62, 64, 65, 67],   // C D E F G
        pattern: [
            // 句 1：E E F G | G F E D
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 65, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 67, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 62, duration: 1),
            // 句 2：C C D E | E. D D
            .init(pitch: 60, duration: 1), .init(pitch: 60, duration: 1),
            .init(pitch: 62, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 64, duration: 1.5), .init(pitch: 62, duration: 0.5),
            .init(pitch: 62, duration: 2),
            // 句 3（反复 1）：E E F G | G F E D
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 65, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 67, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 62, duration: 1),
            // 句 4：C C D E | D. C C
            .init(pitch: 60, duration: 1), .init(pitch: 60, duration: 1),
            .init(pitch: 62, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 62, duration: 1.5), .init(pitch: 60, duration: 0.5),
            .init(pitch: 60, duration: 2),
            // 句 5（中段）：D D E C | D E. F E C
            .init(pitch: 62, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 60, duration: 1),
            .init(pitch: 62, duration: 1), .init(pitch: 64, duration: 0.5),
            .init(pitch: 65, duration: 0.5), .init(pitch: 64, duration: 1),
            .init(pitch: 60, duration: 1),
            // 句 6：D E. F E D C D G
            .init(pitch: 62, duration: 1), .init(pitch: 64, duration: 0.5),
            .init(pitch: 65, duration: 0.5), .init(pitch: 64, duration: 1),
            .init(pitch: 62, duration: 1),
            .init(pitch: 60, duration: 1), .init(pitch: 62, duration: 1),
            .init(pitch: 67, duration: 1),
            // 句 7（再现）：E E F G | G F E D
            .init(pitch: 64, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 65, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 67, duration: 1), .init(pitch: 65, duration: 1),
            .init(pitch: 64, duration: 1), .init(pitch: 62, duration: 1),
            // 句 8（结束）：C C D E | D. C C —
            .init(pitch: 60, duration: 1), .init(pitch: 60, duration: 1),
            .init(pitch: 62, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 62, duration: 1.5), .init(pitch: 60, duration: 0.5),
            .init(pitch: 60, duration: 4)
        ]
    )

    // MARK: - 高难度

    /// 献给爱丽丝：完整 A-B-A 三段（约 32 小节）。
    /// A 段为大家熟知的 E-D#-E-D#-E... 主题，B 段经 G-F-E 下行到 A 再现 A 段。
    static let furElise = Song(
        title: "献给爱丽丝",
        subtitle: "Für Elise · A-B-A",
        difficulty: .hard,
        bpm: 80,
        timeSignature: .threeEight,
        // 完整音域：E3 → E5 含黑键 G#3(56) / D#5(75)
        lanes: [52, 55, 56, 57, 60, 64, 68, 69, 71, 72, 74, 75, 76],
        pattern: [
            // === A 段 ===
            // 句 1：E D# E D# E B D C A —
            .init(pitch: 76, duration: 0.5), .init(pitch: 75, duration: 0.5),
            .init(pitch: 76, duration: 0.5), .init(pitch: 75, duration: 0.5),
            .init(pitch: 76, duration: 0.5), .init(pitch: 71, duration: 0.5),
            .init(pitch: 74, duration: 0.5), .init(pitch: 72, duration: 0.5),
            .init(pitch: 69, duration: 1.5),
            // 句 2：C E A B —
            .init(pitch: 60, duration: 0.5), .init(pitch: 64, duration: 0.5),
            .init(pitch: 69, duration: 0.5), .init(pitch: 71, duration: 1.5),
            // 句 3：E G# B C —
            .init(pitch: 64, duration: 0.5), .init(pitch: 68, duration: 0.5),
            .init(pitch: 71, duration: 0.5), .init(pitch: 72, duration: 1.5),
            // 句 4（重复 A）：E D# E D# E B D C A —
            .init(pitch: 76, duration: 0.5), .init(pitch: 75, duration: 0.5),
            .init(pitch: 76, duration: 0.5), .init(pitch: 75, duration: 0.5),
            .init(pitch: 76, duration: 0.5), .init(pitch: 71, duration: 0.5),
            .init(pitch: 74, duration: 0.5), .init(pitch: 72, duration: 0.5),
            .init(pitch: 69, duration: 1.5),
            // 句 5：C E A B —
            .init(pitch: 60, duration: 0.5), .init(pitch: 64, duration: 0.5),
            .init(pitch: 69, duration: 0.5), .init(pitch: 71, duration: 1.5),
            // 句 6（收 A 段）：E C B A —
            .init(pitch: 64, duration: 0.5), .init(pitch: 72, duration: 0.5),
            .init(pitch: 71, duration: 0.5), .init(pitch: 69, duration: 1.5),

            // === B 段（中段，明亮 C 大调走向）===
            // 句 7：B C D E —
            .init(pitch: 71, duration: 0.5), .init(pitch: 72, duration: 0.5),
            .init(pitch: 74, duration: 0.5), .init(pitch: 76, duration: 1.5),
            // 句 8：G C D E F
            .init(pitch: 55, duration: 0.5), .init(pitch: 72, duration: 0.5),
            .init(pitch: 74, duration: 0.5), .init(pitch: 76, duration: 0.5),
            .init(pitch: 65, duration: 1),
            // 句 9：F E D
            .init(pitch: 65, duration: 0.5), .init(pitch: 76, duration: 0.5),
            .init(pitch: 75, duration: 0.5), .init(pitch: 76, duration: 0.5),
            .init(pitch: 74, duration: 0.5), .init(pitch: 72, duration: 0.5),
            // 句 10：D C B
            .init(pitch: 74, duration: 0.5), .init(pitch: 72, duration: 0.5),
            .init(pitch: 71, duration: 1),
            .init(pitch: 64, duration: 0.5), .init(pitch: 76, duration: 0.5),
            .init(pitch: 72, duration: 0.5),

            // === A 再现 ===
            .init(pitch: 76, duration: 0.5), .init(pitch: 75, duration: 0.5),
            .init(pitch: 76, duration: 0.5), .init(pitch: 75, duration: 0.5),
            .init(pitch: 76, duration: 0.5), .init(pitch: 71, duration: 0.5),
            .init(pitch: 74, duration: 0.5), .init(pitch: 72, duration: 0.5),
            .init(pitch: 69, duration: 1.5),
            .init(pitch: 60, duration: 0.5), .init(pitch: 64, duration: 0.5),
            .init(pitch: 69, duration: 0.5), .init(pitch: 71, duration: 1.5),
            .init(pitch: 64, duration: 0.5), .init(pitch: 68, duration: 0.5),
            .init(pitch: 71, duration: 0.5), .init(pitch: 72, duration: 1.5),
            // 结尾延音
            .init(pitch: 69, duration: 3)
        ]
    )

    /// 卡农 D 大调：主题 + 加花变奏（共 16 小节）。
    /// 前 8 小节四分音符主题，后 8 小节同主题加八分音符邻音装饰。
    static let canonInD = Song(
        title: "卡农",
        subtitle: "Canon in D · Pachelbel",
        difficulty: .hard,
        bpm: 70,
        timeSignature: .fourFour,
        lanes: [64, 66, 67, 69, 71, 73, 74, 76, 78],
        pattern: [
            // === 主题（8 小节四分音符）===
            .init(pitch: 78, duration: 1), .init(pitch: 76, duration: 1),
            .init(pitch: 74, duration: 1), .init(pitch: 73, duration: 1),
            .init(pitch: 71, duration: 1), .init(pitch: 69, duration: 1),
            .init(pitch: 71, duration: 1), .init(pitch: 73, duration: 1),
            .init(pitch: 74, duration: 1), .init(pitch: 73, duration: 1),
            .init(pitch: 71, duration: 1), .init(pitch: 69, duration: 1),
            .init(pitch: 67, duration: 1), .init(pitch: 66, duration: 1),
            .init(pitch: 67, duration: 1), .init(pitch: 64, duration: 1),
            .init(pitch: 66, duration: 1), .init(pitch: 67, duration: 1),
            .init(pitch: 69, duration: 1), .init(pitch: 71, duration: 1),
            .init(pitch: 73, duration: 1), .init(pitch: 74, duration: 1),
            .init(pitch: 73, duration: 1), .init(pitch: 71, duration: 1),
            .init(pitch: 69, duration: 2), .init(pitch: 67, duration: 2),
            .init(pitch: 66, duration: 4),

            // === 加花变奏（同和声进行 + 八分音符邻音）===
            // m1: F#5 E5 F#5 E5 | D5 C#5 D5 C#5
            .init(pitch: 78, duration: 0.5), .init(pitch: 76, duration: 0.5),
            .init(pitch: 78, duration: 0.5), .init(pitch: 76, duration: 0.5),
            .init(pitch: 74, duration: 0.5), .init(pitch: 73, duration: 0.5),
            .init(pitch: 74, duration: 0.5), .init(pitch: 73, duration: 0.5),
            // m2: B4 A4 B4 A4 | B4 C#5 D5 C#5
            .init(pitch: 71, duration: 0.5), .init(pitch: 69, duration: 0.5),
            .init(pitch: 71, duration: 0.5), .init(pitch: 69, duration: 0.5),
            .init(pitch: 71, duration: 0.5), .init(pitch: 73, duration: 0.5),
            .init(pitch: 74, duration: 0.5), .init(pitch: 73, duration: 0.5),
            // m3: D5 E5 D5 C#5 | B4 C#5 B4 A4
            .init(pitch: 74, duration: 0.5), .init(pitch: 76, duration: 0.5),
            .init(pitch: 74, duration: 0.5), .init(pitch: 73, duration: 0.5),
            .init(pitch: 71, duration: 0.5), .init(pitch: 73, duration: 0.5),
            .init(pitch: 71, duration: 0.5), .init(pitch: 69, duration: 0.5),
            // m4: G4 A4 G4 F#4 | G4 F#4 E4 F#4
            .init(pitch: 67, duration: 0.5), .init(pitch: 69, duration: 0.5),
            .init(pitch: 67, duration: 0.5), .init(pitch: 66, duration: 0.5),
            .init(pitch: 67, duration: 0.5), .init(pitch: 66, duration: 0.5),
            .init(pitch: 64, duration: 0.5), .init(pitch: 66, duration: 0.5),
            // m5: F#4 G4 A4 B4 | C#5 D5 E5 F#5
            .init(pitch: 66, duration: 0.5), .init(pitch: 67, duration: 0.5),
            .init(pitch: 69, duration: 0.5), .init(pitch: 71, duration: 0.5),
            .init(pitch: 73, duration: 0.5), .init(pitch: 74, duration: 0.5),
            .init(pitch: 76, duration: 0.5), .init(pitch: 78, duration: 0.5),
            // m6: E5 D5 C#5 B4 | A4 G4 F#4 E4
            .init(pitch: 76, duration: 0.5), .init(pitch: 74, duration: 0.5),
            .init(pitch: 73, duration: 0.5), .init(pitch: 71, duration: 0.5),
            .init(pitch: 69, duration: 0.5), .init(pitch: 67, duration: 0.5),
            .init(pitch: 66, duration: 0.5), .init(pitch: 64, duration: 0.5),
            // m7-m8: 收束 A4 (2) G4 (2) | F#4 (4)
            .init(pitch: 69, duration: 2), .init(pitch: 67, duration: 2),
            .init(pitch: 66, duration: 4)
        ]
    )

    static let all: [Song] = [twinkle, maryLamb, jingleBells, odeToJoy, furElise, canonInD]
}

extension TimeSignature {
    static let threeEight = TimeSignature(numerator: 3, denominator: 8)
}
