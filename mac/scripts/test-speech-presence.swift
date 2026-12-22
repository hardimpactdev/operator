import Foundation
import AVFoundation

@main
struct SpeechPresenceChecks {
    static func main() throws {
        let guarder = SpeechPresence()
        let model = URL(fileURLWithPath: CommandLine.arguments[1])
        let count = 24640
        var seed: UInt64 = 7
        let noise = (0..<count).map { i -> Float in
            seed = seed &* 6364136223846793005 &+ 1
            let random = Float(Int(seed >> 33) % 65536) / 32768 - 1
            // Changing room noise clears the old amplitude gate, despite containing no voice.
            let envelope: Float = i < 4000 || i > 21000 ? 0.0003 : 0.014
            return random * envelope
        }
        precondition(SpeechActivity.hasSpeech(noise), "Noise must reproduce the energy gate's false positive")
        var previous: Float = 0
        let breath = noise.map { value -> Float in
            previous = previous * 0.8 + value * 0.2
            return previous
        }
        precondition(SpeechActivity.hasSpeech(breath), "Breath must clear the energy gate")
        let silent = [Float](repeating: 0, count: count)
        var clicks = silent
        for start in stride(from: 1000, to: count - 100, by: 1600) {
            for i in 0..<80 { clicks[start + i] = Float(sin(Double(i) * 2)) * 0.1 }
        }
        for (name, audio) in [("silence", silent), ("varying microphone noise", noise), ("breath", breath), ("clicks", clicks)] {
            let speech = try guarder.hasSpeech(audio, modelURL: model)
            precondition(speech == false, "\(name) classified as speech")
            var calls = 0
            let text = SpeechPresence.decode(speech: speech, empty: { "" }, transcribe: { calls += 1; return "Thank you." })
            precondition(text.isEmpty && calls == 0, "Cohere must not run for no-speech audio")
            print("\(name): no speech, decoder never called")
        }
        // Known spoken closing phrases, including quiet speech and a word ending at stop.
        for path in CommandLine.arguments.dropFirst(2) {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            let audio = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            for scale: Float in [1, 0.02] {
                let speech = try guarder.hasSpeech(audio.map { $0 * scale }, modelURL: model)
                precondition(speech == true, "Spoken closing rejected: \(path), scale \(scale)")
                precondition(SpeechPresence.decode(speech: speech, empty: { "" }, transcribe: { "Thank you." }) == "Thank you.")
            }
            print("\(URL(fileURLWithPath: path).lastPathComponent): spoken closing preserved, normal and quiet")
        }
    }
}
