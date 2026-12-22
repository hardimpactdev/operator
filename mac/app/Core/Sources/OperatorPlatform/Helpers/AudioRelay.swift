import Darwin
import Foundation
import OperatorCore
import Synchronization

/// Recorded audio, operator-native → operator-stt. Each helper gets one end of its own pipe as fd 3;
/// a relay thread copies whole frames from operator-native's pipe to the current speech worker's.
/// A new speech worker gets a new pipe (`attachSpeechWorker`), and operator-native is asked to replay
/// the audio it keeps. Frames (native/Sources/OperatorNative/AudioStream.swift): u8 kind (1 samples,
/// 2 drop), u8 id length, id, u32 offset, u32 count, count × i16, little-endian.
public final class AudioRelay: @unchecked Sendable {
    /// Frames carry at most this many samples (operator-native sends 8,000).
    public static let maxFrameSamples = 1 << 20

    public let openAIAudio = OpenAIAudio()
    private let lock = NSLock()
    private let stopped = Atomic<Bool>(false)
    private var sink: Int32?

    public init() {}

    deinit { if let sink { Darwin.close(sink) } }

    /// The write end of the current speech worker's audio pipe; the relay owns and closes it.
    /// Nil detaches (no speech worker): operator-native keeps the audio and replays it later.
    public func attachSpeechWorker(_ writeFD: Int32?) {
        lock.lock(); defer { lock.unlock() }
        if let sink { Darwin.close(sink) }
        if let writeFD {
            _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
            _ = fcntl(writeFD, F_SETFL, fcntl(writeFD, F_GETFL) | O_NONBLOCK)
        }
        sink = writeFD
    }

    /// Interrupts a full fd-3 pipe before taking the writer lock.
    public func stop() {
        stopped.store(true, ordering: .relaxed)
        attachSpeechWorker(nil)
    }

    public var hasSpeechWorker: Bool {
        lock.lock(); defer { lock.unlock() }
        return sink != nil
    }

    /// Copies frames from `readFD` (operator-native's audio pipe, owned and closed here) on a thread
    /// of its own until the pipe ends. A frame that claims more than `maxFrameSamples` samples ends
    /// the relay and reports `onError`.
    public func relay(from readFD: Int32, onError: @escaping @Sendable (String) -> Void = { _ in }) {
        HelperProcess.thread("audio relay") { [self] in
            defer { Darwin.close(readFD) }
            while let frame = Self.readFrame(readFD, onError: onError) { forward(frame) }
        }
    }

    /// One whole frame, or nil at the end of the stream or for a frame that is too large.
    static func readFrame(_ fd: Int32, onError: (String) -> Void) -> [UInt8]? {
        guard let head = readExactly(fd, 2), let rest = readExactly(fd, Int(head[1]) + 8) else { return nil }
        let count = Int(rest[rest.count - 4]) | Int(rest[rest.count - 3]) << 8 | Int(rest[rest.count - 2]) << 16 | Int(rest[rest.count - 1]) << 24
        guard count <= maxFrameSamples else {
            onError("Bad audio frame (\(count) samples); audio relay stopped.")
            return nil
        }
        guard let samples = readExactly(fd, count * 2) else { return nil }
        return head + rest + samples
    }

    private func forward(_ frame: [UInt8]) {
        openAIAudio.receive(frame)
        lock.lock(); defer { lock.unlock() }
        // No speech worker, or it exited: operator-native keeps the audio and replays it later.
        if let sink, !writeFrame(sink, frame) {
            Darwin.close(sink)
            self.sink = nil
        }
    }

    private func writeFrame(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count && !stopped.load(ordering: .relaxed) {
            let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, bytes.count - offset) }
            if count > 0 { offset += count }
            else if count < 0 && errno == EINTR { continue }
            else if count < 0 && errno == EAGAIN {
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&descriptor, 1, 50)
            } else { return false }
        }
        return offset == bytes.count
    }

    static func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let read = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + offset, count - offset) }
            if read > 0 { offset += read }
            else if read < 0 && errno == EINTR { continue }
            else { return nil }
        }
        return bytes
    }

    /// A samples frame (kind 1), for tests and tools.
    public static func frame(id: String, offset: UInt32, samples: [Int16]) -> [UInt8] {
        let name = Array(id.utf8.prefix(255))
        var bytes: [UInt8] = [1, UInt8(name.count)] + name
        for value in [offset, UInt32(samples.count)] { withUnsafeBytes(of: value.littleEndian) { bytes += $0 } }
        for sample in samples { withUnsafeBytes(of: sample.littleEndian) { bytes += $0 } }
        return bytes
    }
}
