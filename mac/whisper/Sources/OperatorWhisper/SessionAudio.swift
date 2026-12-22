import Darwin
import Foundation

/// Recordings streamed from operator-native, kept in memory per request ID.
///
/// Frames arrive on fd 3 (a pipe Rust relays from operator-native's fd 3), little-endian:
///   u8 kind (1 = samples, 2 = drop), u8 id length, id (UTF-8), u32 offset, u32 count,
///   count × i16 (16 kHz mono PCM; none for drop)
/// A frame's samples are appended from `offset`: what this worker already has is skipped (a
/// replay after a restart sends everything again) and a frame after a gap is ignored. A session
/// is freed by a drop frame (operator-native released it), by `drop` after its transcription, or
/// when more than `limit` sessions exist (oldest first). A background thread reads the pipe,
/// so audio keeps arriving while the request loop loads the model or transcribes.
final class SessionAudio {
    static let limit = 4

    private var sessions: [(id: String, samples: [Int16])] = []
    private let condition = NSCondition()
    /// Called on the reading thread after a session grew, with its new length (live
    /// language detection watches for enough speech, Text/SpeechRoute.swift).
    var grew: ((String, Int) -> Void)?
    /// Called after a session was freed (a drop frame, `drop`, or the limit): the Operator server
    /// frees its copy too (Server/ServerClient.swift).
    var dropped: ((String) -> Void)?

    /// Reads frames from `fd` on a background thread; without that fd (a worker started by
    /// hand) there is no streamed audio.
    func listen(fd: Int32 = 3) {
        guard fcntl(fd, F_GETFD) != -1 else { return }
        let thread = Thread { [weak self] in
            var reader = FrameReader(fd: fd)
            while let frame = reader.next() {
                self?.receive(kind: frame.kind, id: frame.id, offset: frame.offset, samples: frame.samples)
            }
            try? FileHandle.standardError.write(contentsOf: Data("operator-stt: audio stream closed\n".utf8))
        }
        thread.name = "operator-stt audio"
        thread.start()
    }

    func receive(kind: UInt8, id: String, offset: Int, samples: [Int16]) {
        condition.lock()
        var length: Int?
        var freed: [String] = []
        defer {
            condition.unlock()
            if let length { grew?(id, length) }
            for id in freed { dropped?(id) }
        }
        if kind == 2 {
            if sessions.contains(where: { $0.id == id }) { freed.append(id) }
            sessions.removeAll { $0.id == id }
            return
        }
        guard kind == 1 else { return }
        var index = sessions.firstIndex { $0.id == id }
        if index == nil {
            // A session starts at offset 0; a later frame of an unknown session was dropped.
            guard offset == 0 else { return }
            sessions.append((id, []))
            if sessions.count > SessionAudio.limit {
                freed += sessions.prefix(sessions.count - SessionAudio.limit).map(\.id)
                sessions.removeFirst(sessions.count - SessionAudio.limit)
            }
            index = sessions.count - 1
        }
        let have = sessions[index!].samples.count
        guard offset <= have else { return }
        let skip = have - offset
        if skip < samples.count {
            sessions[index!].samples += samples[skip...]
            length = sessions[index!].samples.count
        }
        condition.broadcast()
    }

    /// Samples `[start, end)` of a session, waiting up to `timeout` for them to arrive.
    /// Returns what is there after the wait (possibly fewer), or nil for an unknown session.
    func samples(_ id: String, from start: Int = 0, to end: Int, timeout: TimeInterval) -> [Int16]? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while (sessions.first { $0.id == id }?.samples.count ?? -1) < end, condition.wait(until: deadline) {}
        guard let samples = sessions.first(where: { $0.id == id })?.samples else { return nil }
        let start = max(0, start), stop = min(end, samples.count)
        return start < stop ? Array(samples[start..<stop]) : []
    }

    /// Samples `[start, end)` of a session when all of them are there now, else nil. Never waits:
    /// a disposable pass must not hold the work queue for audio that was released.
    func available(_ id: String, from start: Int, to end: Int) -> [Int16]? {
        condition.lock()
        defer { condition.unlock() }
        guard let samples = sessions.first(where: { $0.id == id })?.samples, start >= 0, start <= end, end <= samples.count else { return nil }
        return Array(samples[start..<end])
    }

    func count(_ id: String) -> Int? {
        condition.lock()
        defer { condition.unlock() }
        return sessions.first { $0.id == id }?.samples.count
    }

    func drop(_ id: String) {
        condition.lock()
        let known = sessions.contains { $0.id == id }
        sessions.removeAll { $0.id == id }
        condition.unlock()
        if known { dropped?(id) }
    }

    /// Every session's ID and length, oldest first.
    func snapshot() -> [(id: String, count: Int)] {
        condition.lock()
        defer { condition.unlock() }
        return sessions.map { ($0.id, $0.samples.count) }
    }

    /// Where `slice` lies in a session (newest first): its ID and offset, or nil. The Operator server
    /// has the sessions too, so a request can name samples instead of sending them.
    func locate(_ slice: [Int16]) -> (id: String, offset: Int)? {
        guard !slice.isEmpty else { return nil }
        condition.lock()
        defer { condition.unlock() }
        for session in sessions.reversed() where session.samples.count >= slice.count {
            let found: Int? = session.samples.withUnsafeBufferPointer { all in
                slice.withUnsafeBufferPointer { wanted in
                    let first = wanted[0], bytes = wanted.count * 2
                    for start in 0...(all.count - wanted.count) where all[start] == first {
                        if memcmp(all.baseAddress! + start, wanted.baseAddress!, bytes) == 0 { return start }
                    }
                    return nil
                }
            }
            if let found { return (session.id, found) }
        }
        return nil
    }
}

/// Parses the frame stream; `next()` returns nil at the end of the stream or on a bad frame.
struct FrameReader {
    let fd: Int32

    struct Frame {
        let kind: UInt8
        let id: String
        let offset: Int
        let samples: [Int16]
    }

    /// Frames carry at most this many samples (operator-native sends 8,000).
    static let maxCount = 1 << 20

    private func read(_ count: Int) -> Data? {
        var data = Data(count: count)
        var done = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            while done < count {
                let n = Darwin.read(fd, raw.baseAddress! + done, count - done)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                done += n
            }
            return true
        }
        return ok ? data : nil
    }

    mutating func next() -> Frame? {
        guard let head = read(2) else { return nil }
        let kind = head[0]
        guard let name = read(Int(head[1])), let numbers = read(8) else { return nil }
        let u32 = { (o: Int) -> Int in numbers[o..<(o + 4)].enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) } }
        let offset = u32(0), count = u32(4)
        guard count <= FrameReader.maxCount, let payload = read(count * 2) else {
            try? FileHandle.standardError.write(contentsOf: Data("operator-stt: bad audio frame (\(count) samples)\n".utf8))
            return nil
        }
        let samples = payload.withUnsafeBytes { raw in
            (0..<count).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 2 * $0, as: Int16.self)) }
        }
        return Frame(kind: kind, id: String(decoding: name, as: UTF8.self), offset: offset, samples: samples)
    }
}
