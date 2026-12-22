import AVFoundation
import Foundation

/// The bundled Silero VAD model (FluidAudio's Core ML conversion, MIT; see silero-vad/LICENSE),
/// loaded once on the CPU when the first recording with pause transcription starts. CPU only:
/// no Neural Engine compile and no contention with MLX on the GPU. Nothing runs while idle.
final class SileroModel: @unchecked Sendable {
    static let shared = SileroModel()
    private let lock = NSLock()
    private var manager: SileroPredictor?
    private(set) var loadSeconds: Double?

    /// `silero-vad/` beside the operator-native binary (app Resources, src-tauri/binaries in development).
    static var url: URL { SileroPredictor.bundledURL }

    func load() throws -> SileroPredictor {
        lock.lock(); defer { lock.unlock() }
        if let manager { return manager }
        let started = DispatchTime.now().uptimeNanoseconds
        let manager = try SileroPredictor(url: Self.url)
        loadSeconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        self.manager = manager
        return manager
    }
}

/// One recording's pause detection. `append` takes the recording's 16-bit samples on the capture
/// queue; exact 4096-sample chunks go, in order, to one task that applies the running gain, asks
/// Silero for the chunk's probability and runs `PauseRule`. `onPause(end, cut)` gets sample
/// positions in the recording. At stop, `complete` lets it finish the queued chunks and reports
/// where Silero last heard speech; `finish()` (cancel) drops them.
final class PauseVAD: @unchecked Sendable {
    /// `speechEnd`: end of the last chunk at or above the speech threshold (0: none), in samples.
    struct Stats { var chunks = 0; var seconds = 0.0; var speechEnd = 0; var error: String? }
    private var chunker = PauseChunker()
    private let continuation: AsyncStream<[Float]>.Continuation
    private let task: Task<Stats, Never>

    /// `onPause(end, cut, sentence)`: `sentence` for sentence cuts (SentenceRule).
    init(onProbability: (@Sendable (Float) -> Void)? = nil, onPause: @escaping @Sendable (_ end: Int, _ cut: Int, _ sentence: Bool) -> Void) {
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        self.continuation = continuation
        task = Task.detached(priority: .userInitiated) {
            var stats = Stats()
            do {
                let manager = try SileroModel.shared.load()
                let state = try SileroPredictor.State()
                var context = [Float](repeating: 0, count: SileroPredictor.context)
                var gain = RunningGain()
                var rule = PauseRule()
                var sentences = SentenceSettings.fromEnvironment().map { SentenceRule(settings: $0) }
                var end = 0
                for await samples in stream {
                    if Task.isCancelled { break }
                    // Sentence gaps in this chunk, while Silero is in speech (as of the chunk before).
                    if let cut = sentences?.add(samples, speech: rule.speech) { onPause(cut.end, cut.cut, true) }
                    var chunk = samples
                    gain.apply(&chunk)
                    let started = DispatchTime.now().uptimeNanoseconds
                    let probability = try manager.probability(state: state) { buffer in
                        _ = buffer.update(from: context)
                        let tail = UnsafeMutableBufferPointer(rebasing: buffer.dropFirst(context.count))
                        _ = tail.update(from: chunk)
                    }
                    context = Array(chunk.suffix(SileroPredictor.context))
                    stats.seconds += Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
                    stats.chunks += 1
                    end += PauseSettings.chunk
                    if probability >= PauseSettings.speech { stats.speechEnd = end }
                    onProbability?(probability)
                    if let pause = rule.update(probability: probability, chunkEnd: end) {
                        if let last = sentences?.lastCut { sentences?.lastCut = max(last, pause.cut) }
                        onPause(pause.end, pause.cut, false)
                    }
                }
            } catch {
                stats.error = "\(error)"
                // Nothing reads the stream any more: end it, so the recording's chunks are not
                // buffered until the stop.
                continuation.finish()
            }
            return stats
        }
    }

    /// Capture queue only.
    func append(_ pcm: [Int16]) {
        for chunk in chunker.add(pcm) { continuation.yield(chunk) }
    }

    /// Ends the recording's detection without waiting for queued chunks.
    func finish() {
        task.cancel()
        continuation.finish()
    }

    /// At stop: processes the queued chunks (normally done within a millisecond), then calls
    /// `done` with the stats, or with nil after `timeout` seconds (the model is still loading).
    func complete(timeout: Double, _ done: @escaping @Sendable (Stats?) -> Void) {
        continuation.finish()
        let lock = NSLock()
        nonisolated(unsafe) var called = false
        let once: @Sendable (Stats?) -> Void = { stats in
            lock.lock(); let first = !called; called = true; lock.unlock()
            if first { done(stats) }
        }
        Task.detached { [task] in once(await task.value) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once(nil) }
    }

    /// Processes every queued chunk, then returns the counts (tests and `--pause-check`).
    func drain() async -> Stats {
        continuation.finish()
        return await task.value
    }

    /// Reports the outcome on stderr (Operator's log) once detection has ended, a load failure included.
    func report(_ requestID: String) {
        Task.detached { [task] in
            let stats = await task.value
            if let error = stats.error {
                try? FileHandle.standardError.write(contentsOf: Data("operator-native: pause detection is unavailable: \(error)\n".utf8))
                return
            }
            let load = SileroModel.shared.loadSeconds.map { String(format: " (model loaded in %.1f ms)", $0 * 1000) } ?? ""
            try? FileHandle.standardError.write(contentsOf: Data(String(format: "operator-native: pause detection %@: %d chunks, %.2f ms in Silero%@\n",
                                                       requestID, stats.chunks, stats.seconds * 1000, load).utf8))
        }
    }
}

/// `operator-native --pause-check <wav>...`: runs each 16 kHz recording through the same path as a
/// live one (16-bit samples in uneven capture-sized blocks, PauseVAD) and prints one JSON line per
/// file: `pauses` as [end, cut] samples ([end, cut, 1] for sentence cuts), per-chunk `probabilities`, chunks and seconds in Silero.
/// The first line reports the model load. Exits 1 on any error.
func runPauseCheck(_ paths: [String]) -> Never {
    func line(_ object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self)); fflush(stdout)
    }
    let done = DispatchSemaphore(value: 0)
    var failed = false
    Task.detached {
        do {
            _ = try SileroModel.shared.load()
            line(["model": SileroModel.url.path, "loadSeconds": SileroModel.shared.loadSeconds ?? 0])
            for path in paths {
                let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
                guard file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1,
                      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
                    throw NSError(domain: "Operator", code: 4, userInfo: [NSLocalizedDescriptionKey: "\(path) is not 16 kHz mono."])
                }
                try file.read(into: buffer)
                let pcm = (0..<Int(buffer.frameLength)).map { CaptureBuffer.pcm16(buffer.floatChannelData![0][$0]) }
                // Written by the detection task only; read after `drain()` has awaited it.
                final class Found: @unchecked Sendable { var pauses: [[Int]] = []; var probabilities: [Double] = [] }
                let found = Found()
                let vad = PauseVAD(onProbability: { found.probabilities.append(Double($0)) },
                                   onPause: { found.pauses.append($2 ? [$0, $1, 1] : [$0, $1]) })
                // Uneven blocks, as devices deliver them (the chunker must not care).
                var i = 0, k = 0
                while i < pcm.count {
                    let n = [160, 441, 1024, 3000, 7][k % 5]
                    vad.append(Array(pcm[i..<min(i + n, pcm.count)]))
                    i += n; k += 1
                }
                let stats = await vad.drain()
                if let error = stats.error { throw NSError(domain: "Operator", code: 5, userInfo: [NSLocalizedDescriptionKey: error]) }
                line(["file": path, "samples": pcm.count, "pauses": found.pauses, "probabilities": found.probabilities,
                      "chunks": stats.chunks, "sileroSeconds": stats.seconds, "speechEnd": stats.speechEnd])
            }
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("operator-native --pause-check: \(error)\n".utf8))
            failed = true
        }
        done.signal()
    }
    done.wait()
    exit(failed ? 1 : 0)
}
