import AVFoundation
import Darwin

// Checks operator-native's in-memory recordings (AudioStream.swift, CaptureBuffer in Microphone.swift):
// the frames it streams, release, replay and the session limit, and that its 16-bit samples
// equal what AVAudioFile wrote into the former WAV recordings.
// Run: swiftc native/Sources/OperatorNative/AudioStream.swift native/Sources/OperatorNative/SpeechGate.swift \
//        native/Sources/OperatorNative/Microphone.swift shared/ScratchDirectory.swift scripts/test-audio-stream.swift -o /tmp/t && /tmp/t
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ message: @autoclosure () -> String) {
    if !ok { failures += 1; print("FAIL: \(message())") }
}

struct Frame: Equatable { let kind: UInt8; let id: String; let offset: Int; let samples: [Int16] }

/// Reads frames until the writer has been quiet for 300 ms (the pipe holds only 64 KB).
func frames(_ fd: Int32) -> [Frame] {
    var bytes = [UInt8]()
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    while true {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, 300) > 0 else { break }
        let n = read(fd, &buffer, buffer.count)
        if n <= 0 { break }
        bytes += buffer[0..<n]
    }
    var out: [Frame] = []
    var i = 0
    func u32(_ o: Int) -> Int { (0..<4).reduce(0) { $0 | Int(bytes[o + $1]) << (8 * $1) } }
    while i + 2 <= bytes.count {
        let kind = bytes[i], length = Int(bytes[i + 1])
        let id = String(decoding: bytes[(i + 2)..<(i + 2 + length)], as: UTF8.self)
        let o = i + 2 + length
        let offset = u32(o), count = u32(o + 4)
        let samples = (0..<count).map { Int16(bitPattern: UInt16(bytes[o + 8 + 2 * $0]) | UInt16(bytes[o + 9 + 2 * $0]) << 8) }
        out.append(Frame(kind: kind, id: id, offset: offset, samples: samples))
        i = o + 8 + 2 * count
    }
    return out
}

func settle() { Thread.sleep(forTimeInterval: 0.2) }

@main
enum AudioStreamTests {
    static func main() {
        var fds: [Int32] = [0, 0]
        precondition(pipe(&fds) == 0)
        _ = fcntl(fds[1], F_SETFL, fcntl(fds[1], F_GETFL) | O_NONBLOCK)
        var streamFailures = 0
        let sessions = AudioSessions(fd: fds[1], onStreamFailure: { streamFailures += 1 })
        let a = (0..<20000).map { Int16(truncatingIfNeeded: $0 &* 13) }

        sessions.begin("a")
        sessions.append("a", Array(a[0..<12000]))
        sessions.append("a", Array(a[12000...]))
        settle()
        var got = frames(fds[0])
        check(got.allSatisfy { $0.kind == 1 && $0.id == "a" }, "sample frames for a")
        check(got.flatMap(\.samples) == a, "all samples, in order")
        check(got.map(\.offset) == got.indices.map { i in got[..<i].reduce(0) { $0 + $1.samples.count } }, "offsets are running sample counts")
        check(got.allSatisfy { $0.samples.count <= AudioSessions.chunk }, "frames are at most one chunk")
        check(sessions.count("a") == 20000, "count")

        // Replay sends everything again from the start (a new speech worker has nothing).
        sessions.replay()
        settle()
        got = frames(fds[0])
        check(got.first?.offset == 0 && got.flatMap(\.samples) == a, "replay resends the whole session")

        // Release frees the session and tells the worker; unknown sessions ignore appends.
        sessions.release("a")
        settle()
        check(frames(fds[0]) == [Frame(kind: 2, id: "a", offset: 0, samples: [])], "drop frame after release")
        check(sessions.count("a") == nil, "released")
        sessions.append("a", [1, 2, 3])
        sessions.release("a")
        settle()
        check(frames(fds[0]).isEmpty, "nothing for a released session")

        // At most `limit` sessions: the oldest is released.
        for i in 0...AudioSessions.limit { sessions.begin("s\(i)"); sessions.append("s\(i)", [Int16(i)]) }
        settle()
        got = frames(fds[0])
        check(sessions.count("s0") == nil && sessions.count("s\(AudioSessions.limit)") == 1, "oldest session released beyond the limit")
        check(got.contains(Frame(kind: 2, id: "s0", offset: 0, samples: [])), "drop frame for the evicted session")

        // A closed pipe reports a fatal stream failure, so the supervisor can replace the helper.
        signal(SIGPIPE, SIG_IGN)
        close(fds[0])
        sessions.begin("closed")
        sessions.append("closed", [1, 2])
        settle()
        check(sessions.count("closed") == 2, "count after the reader closed")
        check(streamFailures == 1, "closed native audio pipe requests helper recovery exactly once")

        // CaptureBuffer: 16-bit samples equal AVAudioFile's conversion of the same floats (the WAVs
        // the speech worker read before), levels and the audio clock.
        var floats: [Float] = (-40000...40000).map { Float($0) / 32768 }
        floats += [1.0, -1.0, 1.5, -1.5, 0.5 / 32768, 1.5 / 32768, 2.5 / 32768, -0.5 / 32768, -2.5 / 32768, .nan]
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<50000 { floats.append(Float.random(in: -1.2...1.2, using: &rng)) }
        let url = FileManager.default.scratchDirectory.appendingPathComponent("operator-audio-stream-\(getpid()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
                                                                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false],
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(floats.count))!
            buffer.frameLength = AVAudioFrameCount(floats.count)
            for i in floats.indices { buffer.floatChannelData![0][i] = floats[i] }
            try file.write(from: buffer)
            file.close()
            let data = try Data(contentsOf: url)
            let body = data.count - floats.count * 2
            let wav = (0..<floats.count).map { Int16(bitPattern: UInt16(data[body + 2 * $0]) | UInt16(data[body + 2 * $0 + 1]) << 8) }
            var p2 = [Int32](repeating: 0, count: 2)
            precondition(pipe(&p2) == 0)
            let store = AudioSessions(fd: p2[1])
            let capture = CaptureBuffer()
            store.begin("wav")
            var heard: [Int16] = []
            capture.begin(session: "wav", sessions: store, listener: { heard += $0 })
            floats.withUnsafeBufferPointer { capture.consume($0.baseAddress!, $0.count) }
            check(abs(capture.currentTime - Double(floats.count) / 16000) < 1e-9, "audio clock")
            check(capture.level().isFinite && capture.level() >= 0, "meter level")
            settle()
            let streamed = frames(p2[0]).flatMap(\.samples)
            let mismatches = zip(streamed, wav).filter { $0 != $1 }.count
            check(streamed.count == wav.count && mismatches == 0, "\(mismatches) of \(wav.count) samples differ from AVAudioFile's")
            check(heard == streamed, "the listener (pause detection) gets the streamed samples")
            capture.end()
            floats.withUnsafeBufferPointer { capture.consume($0.baseAddress!, 10) }
            check(store.count("wav") == floats.count && heard.count == floats.count, "no samples after end()")
            // A NaN or infinite sample must not make the meter level invalid JSON (operator-native aborts on that).
            store.begin("nan")
            capture.begin(session: "nan", sessions: store)
            let bad = [Float](repeating: .nan, count: 320) + [Float](repeating: .infinity, count: 320)
            bad.withUnsafeBufferPointer { capture.consume($0.baseAddress!, $0.count) }
            check(capture.level().isFinite, "meter level stays finite for NaN and infinite samples")

            // The render ring hands blocks over unchanged: same sizes, same samples, in order, across
            // the wrap; a full ring drops and counts a block instead of blocking the I/O thread.
            let ring = RenderRing(channels: 2, maxBlock: 300, seconds: 0.01, rate: 48000)
            check(ring.capacity == 2048 && ring.capacity & (ring.capacity - 1) == 0, "ring capacity: \(ring.capacity)")
            let ringFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
            let out = AVAudioPCMBuffer(pcmFormat: ringFormat, frameCapacity: 300)!
            var produced: [[Float]] = [], consumed: [[Float]] = []
            var next: Float = 0
            func produce(_ count: Int) -> Bool {
                ring.prepare(count)
                check(ring.scratchList[1].mDataByteSize == UInt32(count * 4), "scratch sized for the block")
                var block: [Float] = []
                for i in 0..<count { next += 1; ring.scratch[i] = next; ring.scratch[300 + i] = -next; block.append(next) }
                let ok = ring.commit(count)
                if ok { produced.append(block) }
                return ok
            }
            func consume() { while ring.pop(into: out) { consumed.append((0..<Int(out.frameLength)).map { out.floatChannelData![0][$0] }); check((0..<Int(out.frameLength)).allSatisfy { out.floatChannelData![1][$0] == -out.floatChannelData![0][$0] }, "second channel") } }
            for round in 0..<40 { _ = produce(97 + round * 5 % 200); if round % 3 == 2 { consume() } }
            consume()
            check(produced == consumed && produced.count == 40, "ring blocks: \(produced.count) in, \(consumed.count) out")
            for _ in 0..<6 { _ = produce(300) }
            check(!produce(300) && ring.dropped.load(ordering: .relaxed) == 300, "a full ring drops and counts the block")
            consume()
            check(produced == consumed, "the blocks before the full ring arrive intact")
            ring.reset()
            check(!ring.pop(into: out) && ring.dropped.load(ordering: .relaxed) == 0, "reset empties the ring")

            // MicrophoneCapture converts each block from two reused input buffers instead of a new
            // buffer per callback. AVAudioConverter (48 kHz stereo to 16 kHz mono, as for a
            // built-in microphone) must give the same samples either way.
            func convertAll(_ blocks: [[Float]], reuse: Bool) -> [Float] {
                let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
                let converter = AVAudioConverter(from: ringFormat, to: output)!
                converter.downmix = true
                let reused = [AVAudioPCMBuffer(pcmFormat: ringFormat, frameCapacity: 1024)!, AVAudioPCMBuffer(pcmFormat: ringFormat, frameCapacity: 1024)!]
                var result: [Float] = []
                for (index, block) in blocks.enumerated() {
                    let input = reuse ? reused[index % 2] : AVAudioPCMBuffer(pcmFormat: ringFormat, frameCapacity: AVAudioFrameCount(block.count))!
                    input.frameLength = AVAudioFrameCount(block.count)
                    for i in block.indices { input.floatChannelData![0][i] = block[i]; input.floatChannelData![1][i] = block[i] * 0.5 }
                    let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(Double(block.count) / 3) + 32)!
                    var supplied = false
                    var error: NSError?
                    converter.convert(to: converted, error: &error) { _, status in
                        if supplied { status.pointee = .noDataNow; return nil }
                        supplied = true; status.pointee = .haveData; return input
                    }
                    result += (0..<Int(converted.frameLength)).map { converted.floatChannelData![0][$0] }
                    // The next block overwrites this buffer two blocks later; scribble on the other now.
                    if reuse { let other = reused[(index + 1) % 2]; for i in 0..<1024 { other.floatChannelData![0][i] = .nan; other.floatChannelData![1][i] = .nan } }
                }
                return result
            }
            var blockNoise = SystemRandomNumberGenerator()
            let deviceBlocks = (0..<300).map { i in (0..<[512, 480, 471, 1024, 256][i % 5]).map { _ in Float.random(in: -0.8...0.8, using: &blockNoise) } }
            let fresh = convertAll(deviceBlocks, reuse: false), reusedOut = convertAll(deviceBlocks, reuse: true)
            check(fresh.count > 40000 && fresh == reusedOut, "reused converter inputs give the same samples: \(fresh.count) vs \(reusedOut.count)")

            // The meter follows speech, not raw loudness: a whisper above silence moves it, steady
            // noise settles to rest, and a voice above that noise moves it again.
            var meter = SpeechGate()
            check(meter.display(rms: 0.0004, seconds: 0.02) == 0, "hiss under −60 dBFS rests the meter")
            let whisper = meter.display(rms: 0.002, seconds: 0.02)
            let louder = meter.display(rms: 0.02, seconds: 0.02)
            let dip = meter.display(rms: 0.008, seconds: 0.02)
            check(whisper > 0.015 && louder > whisper && louder < 0.06 && dip < louder, "the meter grows with the voice: \(whisper) \(louder) \(dip)")
            var noise = SpeechGate()
            var settled: Float = 1
            for _ in 0..<150 { settled = noise.display(rms: 0.05, seconds: 0.02) }
            check(settled == 0, "steady noise settles the meter: \(settled)")
            check(noise.display(rms: 0.2, seconds: 0.02) > 0, "a voice above that noise moves the meter")

        } catch {
            check(false, "AVAudioFile: \(error)")
        }

        if failures > 0 { print("Audio stream checks: \(failures) failed"); exit(1) }
        print("Audio stream checks passed: frames, replay, release, session limit, closed pipe, AVAudioFile-identical samples")
    }
}
