import Foundation
import AVFoundation

/// 钢琴音源：加载 GeneralUser GS SoundFont（公共域 GM 音色库），
/// 用 AVAudioUnitSampler 走采样回放，比纯合成自然得多。
/// 接口与之前的合成版一致：prepare / noteOn / noteOff / tearDown。
final class PianoSynth {

    private let engine = AVAudioEngine()
    private let sampler = AVAudioUnitSampler()
    private let reverb = AVAudioUnitReverb()
    private var prepared = false

    /// GM Program 0 = Acoustic Grand Piano；GM Melodic Bank = MSB 0x79 / LSB 0x00。
    private let gmMelodicBankMSB: UInt8 = 0x79
    private let gmMelodicBankLSB: UInt8 = 0x00
    private let pianoProgram: UInt8 = 0

    func prepare() {
        guard !prepared else { return }
        prepared = true

        do {
            try AVAudioSession.sharedInstance().setCategory(.playback,
                                                            mode: .default,
                                                            options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { }

        engine.attach(sampler)
        engine.attach(reverb)

        // 房间感的小混响，让钢琴声更"在场"
        reverb.loadFactoryPreset(.mediumHall)
        reverb.wetDryMix = 18

        engine.connect(sampler, to: reverb, format: nil)
        engine.connect(reverb, to: engine.mainMixerNode, format: nil)
        engine.mainMixerNode.outputVolume = 1.0

        if let sf2URL = Self.soundFontURL() {
            do {
                try sampler.loadSoundBankInstrument(at: sf2URL,
                                                    program: pianoProgram,
                                                    bankMSB: gmMelodicBankMSB,
                                                    bankLSB: gmMelodicBankLSB)
            } catch {
                // 加载失败就让 sampler 用默认 DLS（iOS 自带 GM），仍然比合成好
                print("[PianoSynth] SF2 load failed, falling back to system DLS: \(error)")
            }
        } else {
            print("[PianoSynth] SF2 not bundled, using system DLS fallback")
        }

        do {
            try engine.start()
        } catch {
            print("[PianoSynth] engine start failed: \(error)")
        }
    }

    func tearDown() {
        guard prepared else { return }
        engine.stop()
        prepared = false
    }

    /// 触发一次音。velocity ∈ [0,1]，会映射到 MIDI 0–127。
    func noteOn(midi: UInt8, velocity: Float = 0.8) {
        guard prepared else { return }
        let v = UInt8(max(1, min(127, Int(velocity * 127))))
        sampler.startNote(midi, withVelocity: v, onChannel: 0)
    }

    /// 松手。AVAudioUnitSampler 会按 SF2 的 release 段自然衰减。
    func noteOff(midi: UInt8) {
        guard prepared else { return }
        sampler.stopNote(midi, onChannel: 0)
    }

    // MARK: - Resources

    /// 查找 bundle 中的 SoundFont 文件。SongStore 用过 `MIDI` 文件夹的引用方式（folder type），
    /// 这里同样直接用 Bundle 检索，找不到就返回 nil 走 DLS fallback。
    private static func soundFontURL() -> URL? {
        let bundle = Bundle.main
        // 试 Resources/SoundFonts 直接路径（folder 引用）
        if let url = bundle.url(forResource: "GeneralUser",
                                withExtension: "sf2",
                                subdirectory: "SoundFonts") {
            return url
        }
        // 试根目录（如果 xcodegen 把 sf2 直接拷到了 Resources 根）
        if let url = bundle.url(forResource: "GeneralUser", withExtension: "sf2") {
            return url
        }
        return nil
    }
}
