import Foundation
import Synchronization

/// One producer (the native audio relay) and one socket per recording. Incoming
/// frames can precede configuration, overtake Stop, or replay after a helper exit.
public final class OpenAIAudio: Sendable {
    private let recordings = Mutex<[String: OpenAIRecording]>([:])

    public init() {}

    func start(_ id: String) -> OpenAIRecording {
        let recording = OpenAIRecording()
        recordings.withLock { $0[id] = recording }
        return recording
    }

    func remove(_ id: String) {
        recordings.withLock { $0.removeValue(forKey: id) }?.finish()
    }

    public func receive(_ frame: [UInt8]) {
        guard frame.first == 1, frame.count >= 10 else { return }
        let end = 2 + Int(frame[1])
        guard frame.count >= end + 8, (frame.count - end - 8).isMultiple(of: 2) else { return }
        let id = String(decoding: frame[2..<end], as: UTF8.self)
        guard let recording = recordings.withLock({ $0[id] }) else { return }
        let offset = frame.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: end, as: UInt32.self))) }
        recording.append(offset: offset, pcm: Data(frame[(end + 8)...]))
    }
}

/// 16 → 24 kHz. Keep the fractional position across frame boundaries. Every
/// pair of input samples gives three output samples, including the final tail.
struct PCM24 {
    private var last: Int?
    private var position = 0

    mutating func convert(_ pcm: Data, flush: Bool = false) -> Data {
        var output = Data(capacity: pcm.count * 3 / 2 + 4)
        func write(_ value: Int) {
            withUnsafeBytes(of: Int16(clamping: value).littleEndian) { output.append(contentsOf: $0) }
        }
        pcm.withUnsafeBytes { bytes in
            for index in stride(from: 0, to: bytes.count, by: 2) {
                let current = Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index, as: Int16.self)))
                if let last {
                    while position < 3 {
                        write((last * (3 - position) + current * position) / 3)
                        position += 2
                    }
                    position -= 3
                }
                last = current
            }
        }
        if flush, let last {
            while position < 3 { write(last); position += 2 }
            self.last = nil
        }
        return output
    }
}

/// Commit acknowledgements on a single socket identify turns in recording order.
/// Completion events can arrive in any order, including before their acknowledgement.
private struct TranscriptionTurns {
    var count = 0
    private var ids: [String] = []
    private var finals: [String: Result<String, OpenAIError>] = [:]
    private var resolved = 0
    private(set) var text = ""
    var complete: Bool { resolved == count }

    mutating func receive(_ event: HelperJSON, id: String) throws -> Bool {
        switch event["type"]?.string {
        case "input_audio_buffer.committed":
            guard ids.count < count, !ids.contains(id) else { return false }
            ids.append(id)
        case "conversation.item.input_audio_transcription.completed":
            guard count > 0, finals[id] == nil else { return false }
            let part = event["transcript"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            finals[id] = part.isEmpty ? .failure(.incomplete) : .success(part)
        case "conversation.item.input_audio_transcription.failed":
            if finals[id] == nil { finals[id] = .failure(.classify(event["error"])) }
        default: return false
        }
        let previous = resolved
        while resolved < ids.count, let final = finals[ids[resolved]] {
            let part = try final.get()
            if !text.isEmpty { text.append(" ") }
            text.append(part)
            resolved += 1
        }
        return resolved != previous
    }
}

final class OpenAIRecording: Sendable {
    private enum Input: Sendable {
        case audio(Int, Data), pause(Int), stop(Int, Int?), event(HelperJSON), failed(OpenAIError)
    }

    private let input = AsyncStream.makeStream(of: Input.self)
    func append(offset: Int, pcm: Data) { input.continuation.yield(.audio(offset, pcm)) }
    func pause(at sample: Int) { input.continuation.yield(.pause(sample)) }
    func stop(samples: Int, speechEnd: Int? = nil) { input.continuation.yield(.stop(samples, speechEnd)) }
    func finish() { input.continuation.finish() }

    func stream(_ socket: any TranscriptionSocket, mode: OpenAITranscriptionMode,
                preview: (@Sendable (String) async -> Void)?) async throws -> String {
        let receiver = Task {
            do {
                while !Task.isCancelled {
                    let event = try await socket.receive()
                    input.continuation.yield(.event(event))
                }
            } catch { input.continuation.yield(.failed(error as? OpenAIError ?? .service)) }
        }
        defer { receiver.cancel(); finish() }
        var turns = TranscriptionTurns()
        var converter = PCM24()
        var sent = 0
        var pending = Data()
        var cuts: [Int] = []
        var lastCut = 0
        var hasSignal = false
        var stop: (samples: Int, speechEnd: Int?)?
        var drained = false
        var partials = [String: String]()

        // Silero reports a point 350 ms before the end of the pause. Hold a little
        // more than this on Standard so a late hint can split a frame accurately.
        let holdback = mode == .standard ? 12_000 : 0
        func send(through end: Int, commit: Bool) async throws {
            let length = 2 * (end - sent)
            let fresh = pending.prefix(length)
            if !hasSignal { hasSignal = fresh.contains { $0 != 0 } }
            let pcm = converter.convert(fresh, flush: commit)
            pending.removeFirst(length)
            sent = end
            if !pcm.isEmpty {
                try await socket.send(["type": "input_audio_buffer.append", "audio": .string(pcm.base64EncodedString())])
            }
            if commit {
                // A failed speech detector can leave a completely silent buffer.
                if hasSignal {
                    try Task.checkCancellation()
                    try await socket.send(["type": "input_audio_buffer.commit"])
                    turns.count += 1
                }
                lastCut = end
                hasSignal = false
                converter = PCM24()
            }
        }

        for await message in input.stream {
            try Task.checkCancellation()
            switch message {
            case .audio(let offset, let pcm):
                let received = sent + pending.count / 2
                // Adoption or a helper restart can replay audio starting at zero.
                guard !drained, offset <= received else { continue }
                let skip = 2 * (received - offset)
                guard skip < pcm.count else { continue }
                pending.append(pcm.dropFirst(skip))
            case .pause(let cut):
                // If a hint arrived too late, leave the phrase in the next turn.
                guard mode == .standard, stop == nil, cut >= sent, cut > (cuts.last ?? lastCut) else { continue }
                cuts.append(cut)
            case .stop(let samples, let speechEnd):
                if stop == nil { stop = (samples, speechEnd) }
            case .failed(let reason): throw reason
            case .event(let event):
                let type = event["type"]?.string
                if type == "error" { throw OpenAIError.classify(event["error"]) }
                guard let id = event["item_id"]?.string, !id.isEmpty,
                      event["content_index"]?.int ?? 0 == 0 else { continue }
                if type == "conversation.item.input_audio_transcription.delta" {
                    if mode == .live, let preview, let delta = event["delta"]?.string {
                        partials[id, default: ""] += delta
                        await preview(partials[id] ?? "")
                    }
                } else if try turns.receive(event, id: id), mode == .standard, stop == nil, let preview {
                    await preview(turns.text)
                }
            }

            if !drained {
                let received = sent + pending.count / 2
                if let stop, received > stop.samples { throw OpenAIError.incomplete }
                while let cut = cuts.first, cut <= received {
                    try await send(through: cut, commit: true)
                    cuts.removeFirst()
                }
                if let stop, received == stop.samples {
                    // After a completed phrase, do not manufacture a turn for trailing room noise.
                    if lastCut < received, turns.count == 0 || (stop.speechEnd ?? received) > lastCut {
                        try await send(through: received, commit: true)
                    }
                    drained = true
                } else if received - holdback > sent {
                    try await send(through: received - holdback, commit: false)
                }
            }
            if drained && turns.complete { return turns.text }
        }
        throw CancellationError()
    }
}
