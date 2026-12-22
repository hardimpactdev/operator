import Foundation
import MLX

/// `operator-stt detect <Whisper model folder> <speech seconds,...> <wav>...`: Whisper's language
/// detection on each file's first N seconds of speech (SpeechRouting.speechPrefix) and on the whole
/// file (its first 30 s), for measurements. One JSON object per file and length: the top five
/// languages with their probabilities, the probability mass on Cohere's 14 languages, and the time.
enum DetectTool {
    static func run(directory: URL, lengths: [Double], files: [String]) -> Int32 {
        let out = ProtocolOutput()
        Memory.cacheLimit = Worker.cacheLimit
        do {
            let transcriber = try withError {
                Transcriber(model: try Whisper.load(directory: directory), tokenizer: try WhisperTokenizer(directory: directory))
            }
            // Warm up (first-call kernel setup) before timing.
            // OPERATOR_DETECT_WINDOWS=30,10,5 (seconds): run each
            // detection once per window, the encoder padded to at least that long (30: the product).
            let windows = (ProcessInfo.processInfo.environment["OPERATOR_DETECT_WINDOWS"] ?? "30")
                .split(separator: ",").compactMap { Double($0) }
            _ = transcriber.detectLanguage([Float](repeating: 0, count: 16000))
            for w in windows { _ = transcriber.detectLanguage([Float](repeating: 0, count: 16000), minimumFrames: Int(w * 100)) }
            for file in files {
                let audio = try WAV.read(URL(fileURLWithPath: file))
                for length in lengths + [0] {
                    var end = audio.count
                    if length > 0 {
                        guard let prefix = SpeechRouting.speechPrefix(audio, seconds: length) else {
                            out.emit("detect", ["file": file, "speech": length, "reached": false, "duration": Double(audio.count) / 16000])
                            continue
                        }
                        end = prefix
                    }
                    var row: [String: Any] = ["file": file, "speech": length, "reached": true, "audioSeconds": Double(end) / 16000,
                                              "duration": Double(audio.count) / 16000]
                    for w in windows {
                        let t0 = ProcessInfo.processInfo.systemUptime
                        let found = transcriber.detectLanguage(Array(audio[..<end]), minimumFrames: w >= 30 ? nil : Int(w * 100))
                        let seconds = ProcessInfo.processInfo.systemUptime - t0
                        Memory.clearCache()
                        let cohere = found.filter { SpeechRouting.cohereLanguages.contains($0.language) }.reduce(0) { $0 + $1.probability }
                        row[w >= 30 ? "full" : "w\(Int(w * 10))"] = ["seconds": seconds, "cohereMass": cohere,
                                                                   "top": found.prefix(5).map { [$0.language, $0.probability] as [Any] }]
                    }
                    row["peakMemory"] = Memory.peakMemory
                    out.emit("detect", row)
                }
            }
            return 0
        } catch {
            out.emit("error", ["message": "\(error)"])
            return 1
        }
    }
}
