import AVFoundation
import Observation

// the stall's sounds, synthesised once at launch. a busy market must not turn into noise, so nothing
// here plays per trade: there are two voices and no more. one plays the round that was just won and
// is cut off by the next one, the other is a single looped argument whose loudness and pitch follow
// how hard both sides are trading. more volume makes the same two voices louder, never more of them
@MainActor @Observable
final class ArenaSound {
    static let shared = ArenaSound()

    // why there's no sound, shown in settings
    private(set) var error: String?

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let hits = AVAudioPlayerNode()
    @ObservationIgnored private let voices = AVAudioPlayerNode()
    @ObservationIgnored private let heat = AVAudioUnitVarispeed()
    // one per streak length, 1 to 5 in a row: the buyer's climb a whole tone each, the seller's fall
    @ObservationIgnored private let buyerWins: [AVAudioPCMBuffer]
    @ObservationIgnored private let sellerWins: [AVAudioPCMBuffer]
    @ObservationIgnored private let argument: AVAudioPCMBuffer

    private init() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        // the buyer's two coins go up a fifth, the seller's start lower and go down one
        buyerWins = (0..<5).map { step in
            let note = 880 * pow(2, Double(step) / 6)
            return clink(format, note, note * 1.5)
        }
        sellerWins = (0..<5).map { step in
            let note = 587 * pow(2, -Double(step) / 6)
            return clink(format, note, note / 1.5)
        }
        argument = bickering(format)
        engine.attach(hits)
        engine.attach(voices)
        engine.attach(heat)
        engine.connect(hits, to: engine.mainMixerNode, format: format)
        engine.connect(voices, to: heat, format: format)
        engine.connect(heat, to: engine.mainMixerNode, format: format)
    }

    // the engine only runs while the stall is on screen, and macos stops it when the output device changes
    private func running() -> Bool {
        if engine.isRunning { return true }
        do {
            try engine.start()
        } catch {
            self.error = "Sound failed: \(error.localizedDescription)"
            return false
        }
        error = nil
        voices.stop()
        voices.scheduleBuffer(argument, at: nil, options: .loops)
        voices.volume = 0
        voices.play()
        hits.play()
        return true
    }

    // a round was taken. force is the winner's pull, 0 to 1: a round won on heavy volume rings louder
    func win(buyer: Bool, streak: Int, force: Double, volume: Double) {
        guard volume > 0, running() else { return }
        engine.mainMixerNode.outputVolume = Float(volume)
        hits.volume = Float(0.4 + 0.6 * force)
        hits.scheduleBuffer((buyer ? buyerWins : sellerWins)[min(streak, 5) - 1], at: nil, options: .interrupts)
    }

    // the two of them arguing over the counter, level 0 to 1: louder, faster and higher as it heats up.
    // silence doesn't start the engine
    func haggle(_ level: Double, volume: Double) {
        guard level > 0, volume > 0 else {
            voices.volume = 0
            return
        }
        guard running() else { return }
        engine.mainMixerNode.outputVolume = Float(volume)
        voices.volume = Float(level * 0.5)
        heat.rate = Float(0.8 + 0.5 * level)
    }

    func silence() {
        voices.volume = 0
        engine.pause()
    }
}

// two coins on a counter: struck metal is a few partials that aren't multiples of each other and die fast
private func clink(_ format: AVAudioFormat, _ first: Double, _ second: Double) -> AVAudioPCMBuffer {
    let rate = format.sampleRate
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 0.5))!
    buffer.frameLength = buffer.frameCapacity
    let samples = buffer.floatChannelData![0]
    for frame in 0..<Int(buffer.frameLength) {
        let time = Double(frame) / rate
        var value = 0.0
        for (note, start) in [(first, 0.0), (second, 0.09)] where time >= start {
            let age = time - start
            for (partial, level) in [(1.0, 1.0), (2.76, 0.5), (5.4, 0.25)] {
                value += level * sin(2 * .pi * note * partial * age) * exp(-age * (10 + partial * 4))
            }
        }
        samples[frame] = Float(value * 0.25)
    }
    return buffer
}

// two seconds of two people talking over each other without words: twelve syllables, three from
// the buyer's higher voice, three from the seller's lower one, and again. every syllable swells
// from nothing and back, so the loop has no seam
private func bickering(_ format: AVAudioFormat) -> AVAudioPCMBuffer {
    let rate = format.sampleRate
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 2))!
    buffer.frameLength = buffer.frameCapacity
    let samples = buffer.floatChannelData![0]
    for frame in 0..<Int(buffer.frameLength) {
        let syllable = Double(frame) / rate * 6
        let part = syllable - floor(syllable)
        // each syllable of a turn a little higher than the one before, like a sentence being pushed
        let voice = (Int(syllable) / 3 % 2 == 0 ? 150.0 : 105.0) * (1 + 0.06 * Double(Int(syllable) % 3))
        var value = 0.0
        for harmonic in 1...8 {
            value += sin(2 * .pi * voice * Double(harmonic) * part / 6) / Double(harmonic)
        }
        samples[frame] = Float(value * 0.25 * pow(sin(.pi * part), 2))
    }
    return buffer
}
