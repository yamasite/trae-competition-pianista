import Foundation
import AudioToolbox

/// 解析结果
struct ParsedMIDI {
    let notes: [ChartNote]          // 按 beat 升序
    let bpm: Double                 // 取自 tempo track；若文件无 tempo 事件用 120
    let totalBeats: Double          // 末音结束拍
    let timeSignature: TimeSignature
}

enum MIDIParseError: Error, LocalizedError {
    case sequenceFailed
    case loadFailed(OSStatus)
    case empty

    var errorDescription: String? {
        switch self {
        case .sequenceFailed: return "无法创建 MusicSequence"
        case .loadFailed(let s): return "MIDI 加载失败：OSStatus \(s)"
        case .empty: return "MIDI 中没有可识别的音符"
        }
    }
}

enum MIDIParser {

    /// 从本地 URL 解析一个 .mid 文件。
    /// 策略：合并所有 track 的 NoteOn → 一条统一旋律。
    static func parse(url: URL) throws -> ParsedMIDI {
        var sequence: MusicSequence?
        guard NewMusicSequence(&sequence) == noErr, let seq = sequence else {
            throw MIDIParseError.sequenceFailed
        }
        defer { DisposeMusicSequence(seq) }

        let status = MusicSequenceFileLoad(seq, url as CFURL, .midiType, MusicSequenceLoadFlags())
        guard status == noErr else {
            throw MIDIParseError.loadFailed(status)
        }

        var bpm: Double = 120
        var timeSignature: TimeSignature = .fourFour

        // 1. tempo track + meta（拍号也在 tempo track 上）
        var tempoTrack: MusicTrack?
        MusicSequenceGetTempoTrack(seq, &tempoTrack)
        if let tt = tempoTrack {
            iterate(track: tt) { timestamp, type, data, _ in
                if type == kMusicEventType_ExtendedTempo, let d = data {
                    let evt = d.assumingMemoryBound(to: ExtendedTempoEvent.self).pointee
                    if bpm == 120 { bpm = evt.bpm }   // 取第一个 tempo
                } else if type == kMusicEventType_Meta, let d = data {
                    // kMidi_TimeSigMeta = 0x58；MetaEventType has metaEventType + dataLength + data
                    let header = d.assumingMemoryBound(to: MIDIMetaEvent.self).pointee
                    if header.metaEventType == 0x58 {
                        // 拍号：分子 / 2^分母指数
                        let payload = d.advanced(by: MemoryLayout<MIDIMetaEvent>.offset(of: \.data)!)
                            .assumingMemoryBound(to: UInt8.self)
                        let numerator = Int(payload[0])
                        let denominatorPow = Int(payload[1])
                        let denominator = Int(pow(2.0, Double(denominatorPow)))
                        timeSignature = TimeSignature(numerator: numerator, denominator: denominator)
                    }
                }
            }
        }

        // 2. 收集所有 track 的 note
        var trackCount: UInt32 = 0
        MusicSequenceGetTrackCount(seq, &trackCount)

        var collected: [ChartNote] = []
        for idx in 0..<trackCount {
            var track: MusicTrack?
            MusicSequenceGetIndTrack(seq, idx, &track)
            guard let tr = track else { continue }
            iterate(track: tr) { timestamp, type, data, _ in
                guard type == kMusicEventType_MIDINoteMessage, let d = data else { return }
                let note = d.assumingMemoryBound(to: MIDINoteMessage.self).pointee
                // 鼓轨（channel 9）跳过
                if note.channel == 9 { return }
                let n = ChartNote(beat: Double(timestamp),
                                  durationBeats: max(0.05, Double(note.duration)),
                                  midi: note.note)
                collected.append(n)
            }
        }
        guard !collected.isEmpty else { throw MIDIParseError.empty }

        // 3. 按 beat 升序 + 让第一个音从 0 开始
        collected.sort { $0.beat < $1.beat }
        let firstBeat = collected.first!.beat
        if firstBeat > 0 {
            collected = collected.map {
                ChartNote(beat: $0.beat - firstBeat, durationBeats: $0.durationBeats, midi: $0.midi)
            }
        }

        // 4. 同位置同音高去重（多 track 经常 layer 同一旋律）
        var dedup: [ChartNote] = []
        for n in collected {
            if let last = dedup.last,
               last.midi == n.midi,
               abs(last.beat - n.beat) < 0.01 {
                continue
            }
            dedup.append(n)
        }

        let endBeat = dedup.map { $0.beat + $0.durationBeats }.max() ?? 0
        return ParsedMIDI(notes: dedup,
                          bpm: bpm,
                          totalBeats: endBeat,
                          timeSignature: timeSignature)
    }

    private static func iterate(track: MusicTrack,
                                handler: (MusicTimeStamp, MusicEventType, UnsafeRawPointer?, UInt32) -> Void) {
        var iterator: MusicEventIterator?
        NewMusicEventIterator(track, &iterator)
        guard let iter = iterator else { return }
        defer { DisposeMusicEventIterator(iter) }

        var has: DarwinBoolean = false
        MusicEventIteratorHasCurrentEvent(iter, &has)
        while has.boolValue {
            var timestamp: MusicTimeStamp = 0
            var type: MusicEventType = 0
            var data: UnsafeRawPointer?
            var size: UInt32 = 0
            MusicEventIteratorGetEventInfo(iter, &timestamp, &type, &data, &size)
            handler(timestamp, type, data, size)
            MusicEventIteratorNextEvent(iter)
            MusicEventIteratorHasCurrentEvent(iter, &has)
        }
    }
}

// MARK: - 难度估算

enum DifficultyEstimator {

    /// 根据音符密度、音域跨度、黑键比例自动估算难度
    static func estimate(notes: [ChartNote], bpm: Double, totalBeats: Double) -> Difficulty {
        guard !notes.isEmpty else { return .easy }
        let durationSec = totalBeats * 60.0 / bpm
        let nps = Double(notes.count) / max(durationSec, 1)    // notes per second

        let midis = notes.map { Int($0.midi) }
        let span = (midis.max() ?? 60) - (midis.min() ?? 60)
        let blackRatio = Double(midis.filter { isBlackKey(UInt8($0)) }.count) / Double(midis.count)

        // 评分
        var score = 0
        if nps > 5 { score += 2 } else if nps > 3 { score += 1 }
        if span > 30 { score += 2 } else if span > 18 { score += 1 }
        if blackRatio > 0.25 { score += 2 } else if blackRatio > 0.1 { score += 1 }

        if score >= 4 { return .hard }
        if score >= 2 { return .medium }
        return .easy
    }

    private static func isBlackKey(_ midi: UInt8) -> Bool {
        let pc = Int(midi) % 12
        return [1, 3, 6, 8, 10].contains(pc)
    }
}
