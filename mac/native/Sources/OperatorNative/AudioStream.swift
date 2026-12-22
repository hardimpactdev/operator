import Darwin
import Foundation

/// Recorded audio, kept in memory per request ID and streamed to the speech worker.
///
/// Frames go to fd 3, a pipe that Rust relays to operator-stt's fd 3. Little-endian:
///   u8 kind (1 = samples, 2 = drop), u8 id length, id (UTF-8), u32 offset, u32 count,
///   count × i16 (16 kHz mono PCM; none for drop)
/// `offset` is the index of the frame's first sample in its session, so the receiver can skip
/// what it already has and ignore frames after a gap. A session stays here until React
/// releases it (result, cancellation or error); a restarted speech worker gets everything
/// again through `replay()`. The writer sends from each session's buffer with a cursor, so a
/// slow reader never grows a queue. Stdout stays protocol-only.
final class AudioSessions {
    /// Sessions kept at once: the recording plus finished ones that wait for their result.
    static let limit = 4
    /// Samples per frame (0.5 s).
    static let chunk = 8000

    private struct Session {
        let id: String
        var samples: [Int16] = []
        var sent = 0
    }

    private var sessions: [Session] = []
    private var drops: [String] = []
    private var scheduled = false
    private var batchPending = false
    private var fd: Int32
    private let onStreamFailure: () -> Void
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "com.nckrtl.operator.audio-stream", qos: .userInitiated)

    /// Without an open fd 3 (a helper started by hand) nothing is streamed; sessions still count.
    init(fd: Int32 = 3, onStreamFailure: @escaping () -> Void = { exit(1) }) {
        self.onStreamFailure = onStreamFailure
        self.fd = fcntl(fd, F_GETFD) == -1 ? -1 : fd
        if self.fd >= 0 { _ = fcntl(fd, F_SETNOSIGPIPE, 1) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Starts an empty session. Beyond `limit`, the oldest session is released.
    func begin(_ id: String) {
        locked {
            if let i = sessions.firstIndex(where: { $0.id == id }) { sessions.remove(at: i) }
            sessions.append(Session(id: id))
            while sessions.count > AudioSessions.limit {
                let old = sessions.removeFirst()
                drops.append(old.id)
                try? FileHandle.standardError.write(contentsOf: Data("operator-native: released audio \(old.id): more than \(AudioSessions.limit) sessions\n".utf8))
            }
        }
        flush()
    }

    func append(_ id: String, _ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        let startTimer = locked { () -> Bool in
            guard let i = sessions.firstIndex(where: { $0.id == id }) else { return false }
            sessions[i].samples += samples
            guard !batchPending else { return false }
            batchPending = true
            return true
        }
        if startTimer {
            writer.asyncAfter(deadline: .now() + .milliseconds(40)) {
                self.locked { self.batchPending = false }
                self.flush()
            }
        }
    }

    func count(_ id: String) -> Int? {
        locked { sessions.first { $0.id == id }?.samples.count }
    }

    /// Frees the session here and tells the speech worker to free its copy.
    func release(_ id: String) {
        let known = locked { () -> Bool in
            guard let i = sessions.firstIndex(where: { $0.id == id }) else { return false }
            sessions.remove(at: i)
            drops.append(id)
            return true
        }
        if known { flush() }
    }

    /// Sends every session again from its start (a new speech worker has none of them).
    func replay() {
        locked { for i in sessions.indices { sessions[i].sent = 0 } }
        flush()
    }

    /// Pause, stop and replay request immediate delivery on the writer queue.
    func flush() {
        let start = locked { () -> Bool in
            if scheduled { return false }
            scheduled = true
            return true
        }
        if start { writer.async { self.pump() } }
    }

    private enum Work { case drop(String), samples(String, Int, [Int16]) }

    private func pump() {
        while true {
            let work = locked { () -> Work? in
                if !drops.isEmpty { return .drop(drops.removeFirst()) }
                guard let i = sessions.firstIndex(where: { $0.sent < $0.samples.count }) else {
                    scheduled = false
                    return nil
                }
                let start = sessions[i].sent
                let end = min(start + AudioSessions.chunk, sessions[i].samples.count)
                sessions[i].sent = end
                return .samples(sessions[i].id, start, Array(sessions[i].samples[start..<end]))
            }
            switch work {
            case nil: return
            case .drop(let id): write(kind: 2, id: id, offset: 0, samples: [])
            case .samples(let id, let offset, let samples): write(kind: 1, id: id, offset: offset, samples: samples)
            }
        }
    }

    static func frame(kind: UInt8, id: String, offset: Int, samples: [Int16]) -> Data {
        let name = Data(id.utf8.prefix(255))
        var data = Data([kind, UInt8(name.count)])
        data.append(name)
        withUnsafeBytes(of: UInt32(offset).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(samples.count).littleEndian) { data.append(contentsOf: $0) }
        // Apple silicon is little-endian: the samples' memory is the wire format.
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    private func write(kind: UInt8, id: String, offset: Int, samples: [Int16]) {
        guard fd >= 0 else { return }
        let data = AudioSessions.frame(kind: kind, id: id, offset: offset, samples: samples)
        let ok = data.withUnsafeBytes { raw -> Bool in
            var done = 0
            while done < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        _ = poll(&descriptor, 1, 50)
                        continue
                    }
                    return false
                }
                if n == 0 { return false }
                done += n
            }
            return true
        }
        if !ok {
            try? FileHandle.standardError.write(contentsOf: Data("operator-native: audio stream closed: \(String(cString: strerror(errno)))\n".utf8))
            fd = -1
            // fd 3 cannot be reopened here. Let the supervisor report the failed recording and
            // restart this helper with a fresh pipe; never acknowledge future recordings silently.
            onStreamFailure()
        }
    }
}
