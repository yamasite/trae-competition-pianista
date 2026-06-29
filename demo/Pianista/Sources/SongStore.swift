import Foundation
import Combine

/// 维护"内置 MIDI 曲目"的曲库。
/// 启动时扫描 bundle 内的 MIDI 文件，解析成 Song；解析失败时回退到 SongLibrary 的手敲版。
@MainActor
final class SongStore: ObservableObject {

    @Published private(set) var songs: [Song] = []

    /// 内置曲目清单：filename 为 nil 时直接用 staticSong（不解析 MIDI），
    /// 适合"原版 .mid 过于复杂、需要给低难度版手敲简化"的情况。
    private struct BundledTrack {
        let filename: String?  // bundle 内 .mid；nil 表示直接用 staticSong
        let title: String
        let subtitle: String
        let difficulty: Difficulty
        let staticSong: Song?  // 优先于 MIDI；提供时直接套用元数据
    }

    private static let manifest: [BundledTrack] = [
        // 易
        BundledTrack(filename: "twinkle",
                     title: "小星星",
                     subtitle: "Twinkle Twinkle Little Star · Mozart",
                     difficulty: .easy,
                     staticSong: nil),
        BundledTrack(filename: nil,
                     title: "玛丽有只小羊羔",
                     subtitle: "Mary Had a Little Lamb",
                     difficulty: .easy,
                     staticSong: SongLibrary.maryLamb),
        BundledTrack(filename: nil,
                     title: "铃儿响叮当",
                     subtitle: "Jingle Bells · J. Pierpont",
                     difficulty: .easy,
                     staticSong: SongLibrary.jingleBells),
        BundledTrack(filename: "happy_birthday",
                     title: "生日快乐",
                     subtitle: "Happy Birthday to You",
                     difficulty: .easy,
                     // 原 .mid 含右手伴奏过密，demo 切到手敲单声部版
                     staticSong: SongLibrary.happyBirthdaySimple),
        BundledTrack(filename: nil,
                     title: "两只老虎",
                     subtitle: "Frère Jacques",
                     difficulty: .easy,
                     staticSong: SongLibrary.frereJacques),
        BundledTrack(filename: nil,
                     title: "粉刷匠",
                     subtitle: "The Little Painter · 儿歌",
                     difficulty: .easy,
                     staticSong: SongLibrary.painter),
        BundledTrack(filename: nil,
                     title: "月光下",
                     subtitle: "Au Clair de la Lune · 法国童谣",
                     difficulty: .easy,
                     staticSong: SongLibrary.auClairDeLaLune),
        BundledTrack(filename: nil,
                     title: "王老先生有块地",
                     subtitle: "Old MacDonald Had a Farm",
                     difficulty: .easy,
                     staticSong: SongLibrary.oldMacDonald),
        BundledTrack(filename: nil,
                     title: "圣徒进行曲",
                     subtitle: "Oh When the Saints Go Marching In",
                     difficulty: .easy,
                     staticSong: SongLibrary.saintsMarching),
        // 中
        BundledTrack(filename: "ode_to_joy",
                     title: "欢乐颂",
                     subtitle: "Ode to Joy · Beethoven 9",
                     difficulty: .medium,
                     staticSong: nil),
        BundledTrack(filename: "brahms_lullaby",
                     title: "摇篮曲",
                     subtitle: "Wiegenlied · Brahms",
                     difficulty: .medium,
                     staticSong: nil),
        BundledTrack(filename: "bach_prelude",
                     title: "C 大调前奏曲",
                     subtitle: "Prelude in C · BWV 846 · Bach",
                     difficulty: .medium,
                     staticSong: nil),
        // 难
        BundledTrack(filename: "fur_elise",
                     title: "献给爱丽丝",
                     subtitle: "Für Elise · Beethoven",
                     difficulty: .hard,
                     staticSong: nil),
        BundledTrack(filename: "canon",
                     title: "卡农",
                     subtitle: "Canon in D · Pachelbel",
                     difficulty: .hard,
                     staticSong: nil),
        BundledTrack(filename: "turkish_march",
                     title: "土耳其进行曲",
                     subtitle: "Rondo alla Turca · Mozart K331",
                     difficulty: .hard,
                     staticSong: nil)
    ]

    init() {
        reload()
    }

    func reload() {
        var list: [Song] = []
        for t in Self.manifest {
            if let song = loadFromBundle(t) {
                list.append(song)
            }
        }
        // 按难度排序：易 → 中 → 难
        let order: [Difficulty: Int] = [.easy: 0, .medium: 1, .hard: 2]
        list.sort { (order[$0.difficulty] ?? 0) < (order[$1.difficulty] ?? 0) }
        songs = list
    }

    // MARK: - 单首

    private func loadFromBundle(_ track: BundledTrack) -> Song? {
        // 优先用手敲版（适合 .mid 太复杂、需要为低难度简化的曲目）
        if let s = track.staticSong {
            return Song(title: track.title,
                        subtitle: track.subtitle,
                        difficulty: track.difficulty,
                        bpm: s.bpm,
                        timeSignature: s.timeSignature,
                        lanes: s.lanes,
                        explicitNotes: s.makeNotes(),
                        isImported: false)
        }
        guard let filename = track.filename else { return nil }
        guard let url = Bundle.main.url(forResource: filename,
                                        withExtension: "mid",
                                        subdirectory: "MIDI")
                ?? Bundle.main.url(forResource: filename, withExtension: "mid") else {
            return nil
        }
        do {
            let parsed = try MIDIParser.parse(url: url)
            // 把所有音符规范到 C3–C6（36–84）之间：超出范围按八度上下移
            let normalized = parsed.notes.map { Self.normalize(note: $0) }
            let lanes = Array(Set(normalized.map { $0.midi })).sorted()
            return Song(title: track.title,
                        subtitle: track.subtitle,
                        difficulty: track.difficulty,
                        bpm: parsed.bpm,
                        timeSignature: parsed.timeSignature,
                        lanes: lanes,
                        explicitNotes: normalized,
                        isImported: false)
        } catch {
            return nil
        }
    }

    /// 把音高规范到 C3–C6（36–84），超出范围按整八度移动到可视区。
    /// 这样模拟器键盘宽度可控，又保留旋律轮廓。
    private static func normalize(note: ChartNote) -> ChartNote {
        var m = Int(note.midi)
        while m < 48 { m += 12 }     // < C3 上移
        while m > 84 { m -= 12 }     // > C6 下移
        return ChartNote(beat: note.beat,
                         durationBeats: note.durationBeats,
                         midi: UInt8(m))
    }
}
