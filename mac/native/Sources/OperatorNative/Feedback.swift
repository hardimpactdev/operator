import AVFoundation

// Audio remains native. Rust forwards feedback state to the passive React overlay.
final class RecordingFeedback {
    private var startTone: AVAudioPlayer?
    private var stopTone: AVAudioPlayer?
    /// Silence on a loop keeps the output device running. Bluetooth output (AirPods) sleeps after a
    /// few idle seconds and takes 300–700 ms to wake (activation.log, 2026-10-19), which delayed
    /// both tones; awake, they play at once.
    private var silence: AVAudioPlayer?
    /// On the player queue: a recording holds the output awake; `awake` invalidates older releases.
    private var held = false
    private var awake = 0
    private let player = DispatchQueue(label: "com.nckrtl.operator.feedback", qos: .userInteractive)
    init() {
        startTone = try? AVAudioPlayer(data: Self.tone(frequencies: [620, 880]))
        stopTone = try? AVAudioPlayer(data: Self.tone(frequencies: [660, 440]))
        for tone in [startTone, stopTone] { tone?.volume = 0.3; tone?.prepareToPlay() }
        // A 0 Hz tone: two notes of zero samples.
        silence = try? AVAudioPlayer(data: Self.tone(frequencies: [0, 0]))
        silence?.numberOfLoops = -1
        silence?.prepareToPlay()
    }
    /// The shortcut went down: keep the output awake for `seconds`, unless a recording holds it.
    func wake(for seconds: Double) { player.async { [self] in play(); release(after: seconds) } }
    /// A recording started: the output stays awake until `let go`.
    func hold() { player.async { [self] in held = true; play() } }
    /// The recording ended: the output may sleep `seconds` later (after the stop tone).
    func letGo(after seconds: Double) { player.async { [self] in held = false; release(after: seconds) } }
    private func play() {
        awake += 1
        if silence?.isPlaying == false { silence?.play() }
    }
    private func release(after seconds: Double) {
        let generation = awake
        player.asyncAfter(deadline: .now() + seconds) { [self] in
            if generation == awake, !held { silence?.stop() }
        }
    }
    func show(_ state: String) { emit("feedback", ["state": state]) }
    /// Plays off the main thread: play() can block for tens of ms while the output device
    /// wakes, which delayed the recording state. `played` runs on the player queue.
    func sound(start: Bool, played: (() -> Void)? = nil) {
        let tone = start ? startTone : stopTone
        player.async {
            tone?.currentTime = 0
            let started = tone?.play() ?? false
            played?()
            emit("log", ["message": "Recording \(start ? "start" : "stop") sound: \(started ? "playback started" : "audio output unavailable")."])
        }
    }
    // Smooth two-note cues, generated locally. No external sound files or player processes.
    private static func tone(frequencies: [Double]) -> Data {
        let rate = 44100
        let noteSamples = Int(Double(rate) * 0.065)
        var pcm = Data()
        for frequency in frequencies {
            for n in 0..<noteSamples {
                let t = Double(n) / Double(noteSamples)
                let envelope = pow(sin(.pi * t), 2)
                var sample = Int16(sin(2 * .pi * frequency * Double(n) / Double(rate)) * envelope * 14000).littleEndian
                withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
            }
        }
        var wav = Data()
        func tag(_ text: String) { wav.append(contentsOf: text.utf8) }
        func u32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) } }
        tag("RIFF"); u32(UInt32(pcm.count + 36)); tag("WAVEfmt "); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16); tag("data"); u32(UInt32(pcm.count)); wav.append(pcm)
        return wav
    }
}
