import Foundation
import AVFoundation

/// 内置节拍器：用合成 click 声替代音频文件，免去资源依赖。
/// 重音（每小节第一拍）用更高频率，弱拍用低频率。
final class Metronome {

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var accentedBuffer: AVAudioPCMBuffer?
    private var weakBuffer: AVAudioPCMBuffer?
    private var prepared = false

    func prepare() {
        guard !prepared else { return }
        prepared = true

        do {
            try AVAudioSession.sharedInstance().setCategory(.playback,
                                                            mode: .default,
                                                            options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // 音频会话失败不阻塞应用
        }

        engine.attach(player)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        engine.connect(player, to: engine.mainMixerNode, format: format)

        accentedBuffer = Self.makeClick(frequency: 1600, durationMs: 35, format: format)
        weakBuffer = Self.makeClick(frequency: 1000, durationMs: 25, format: format)

        do {
            try engine.start()
            player.play()
        } catch {
            // 引擎启动失败不阻塞
        }
    }

    func tearDown() {
        guard prepared else { return }
        player.stop()
        engine.stop()
        prepared = false
    }

    func tick(accented: Bool) {
        guard prepared, let buffer = accented ? accentedBuffer : weakBuffer else { return }
        player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
    }

    // MARK: - 合成短促 click

    private static func makeClick(frequency: Double,
                                  durationMs: Double,
                                  format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let sampleRate = format.sampleRate
        let frames = AVAudioFrameCount(sampleRate * durationMs / 1000.0)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            return nil
        }
        buffer.frameLength = frames
        guard let channel = buffer.floatChannelData?[0] else { return nil }

        // 正弦 + 指数衰减包络
        for i in 0..<Int(frames) {
            let t = Double(i) / sampleRate
            let envelope = exp(-t * 35)   // 快速衰减
            let sample = sin(2 * .pi * frequency * t) * envelope * 0.6
            channel[i] = Float(sample)
        }
        return buffer
    }
}
