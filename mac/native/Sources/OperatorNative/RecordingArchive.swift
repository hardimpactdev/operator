import Foundation
import CryptoKit

/// Original 16 kHz mono PCM, streamed on a disk queue independent of capture, paste and
/// AudioSessions. Release/replay cannot lose or duplicate the recording.
final class RecordingArchive {
    private final class Recording {
        let directory: URL
        let handle: FileHandle
        var bytes: UInt32 = 0
        var pending = Data()
        var scheduled = false
        init(directory: URL, handle: FileHandle) { self.directory = directory; self.handle = handle }

        func writePending() throws {
            guard !pending.isEmpty else { return }
            try handle.write(contentsOf: pending)
            pending.removeAll(keepingCapacity: true)
        }
    }
    private let queue = DispatchQueue(label: "operator.recording-archive", qos: .utility)
    private let root: URL
    private var recordings: [String: Recording] = [:]
    private let report: (String, String, String?) -> Void
    init(root: URL, report: @escaping (String, String, String?) -> Void) {
        self.root = root.appendingPathComponent("state/transcription-archive", isDirectory: true)
        self.report = report
    }
    private func directory(_ id: String) -> URL {
        let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(key, isDirectory: true)
    }
    private func makeDirectory(_ url: URL) throws {
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { throw Failure("Unsafe recording folder") }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(url.path, 0o700) == 0 else { throw Failure("Could not protect recording folder") }
    }
    private func deleted(_ dir: URL) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent("deleted").path) }
    func begin(_ id: String) {
        queue.async { [self] in
            do {
                try makeDirectory(root)
                let dir = directory(id)
                try makeDirectory(dir)
                guard !deleted(dir) else { return }
                let fd = open(dir.appendingPathComponent("audio.partial").path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Failure("Could not create recording: \(String(cString: strerror(errno)))") }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                recordings[id] = Recording(directory: dir, handle: handle)
                try handle.write(contentsOf: Self.header(bytes: 0))
            } catch { fail(id, error) }
        }
    }
    func append(_ id: String, samples: [Int16]) {
        queue.async { [self] in
            guard let recording = recordings[id] else { return }
            let bytes = samples.count * MemoryLayout<Int16>.size
            guard bytes <= Int(UInt32.max - 36 - recording.bytes) else {
                fail(id, Failure("Recording exceeds WAV size limit"))
                return
            }
            samples.withUnsafeBytes { recording.pending.append(contentsOf: $0) }
            recording.bytes += UInt32(bytes)
            if recording.pending.count >= 1280 { // 40 ms at 16 kHz, including accelerated input.
                writePending(id)
                return
            }
            guard !recording.scheduled else { return }
            recording.scheduled = true
            queue.asyncAfter(deadline: .now() + .milliseconds(40)) { [self] in
                guard recordings[id] === recording else { return }
                recording.scheduled = false
                writePending(id)
            }
        }
    }
    private func writePending(_ id: String) {
        do { try recordings[id]?.writePending() } catch { fail(id, error) }
    }
    func flush(_ id: String) {
        queue.async { self.writePending(id) }
    }
    func finish(_ id: String, discard: Bool = false) {
        queue.async { [self] in
            guard let recording = recordings.removeValue(forKey: id) else { return }
            let partial = recording.directory.appendingPathComponent("audio.partial")
            do {
                if discard || deleted(recording.directory) {
                    try recording.handle.close(); unlink(partial.path); return
                }
                try recording.writePending()
                try recording.handle.seek(toOffset: 0)
                try recording.handle.write(contentsOf: Self.header(bytes: recording.bytes))
                try recording.handle.synchronize()
                try recording.handle.close()
                guard !deleted(recording.directory) else { unlink(partial.path); return }
                let target = recording.directory.appendingPathComponent("audio.wav")
                guard rename(partial.path, target.path) == 0 || (errno == ENOENT && FileManager.default.fileExists(atPath: target.path)) else { throw Failure("Could not finish recording") }
                if deleted(recording.directory) { unlink(target.path); return }
                report(id, "saved", nil)
            } catch { fail(id, error) }
        }
    }
    private func fail(_ id: String, _ error: Error) {
        if let recording = recordings.removeValue(forKey: id) { try? recording.handle.close() }
        let dir = directory(id), message = "\(error)"
        if !deleted(dir),
           (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
           (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true {
            let fd = open(dir.appendingPathComponent("error.txt").path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if fd >= 0 {
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try? handle.write(contentsOf: Data(message.utf8)); try? handle.close()
            }
        }
        report(id, "failed", message)
    }
    /// Tests/shutdown can drain this writer. Normal stop and paste never wait for it.
    func drain() { queue.sync { for id in Array(recordings.keys) { writePending(id) } } }
    static func header(bytes: UInt32) -> Data {
        var data = Data("RIFF".utf8)
        func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        u32(bytes + 36); data.append(Data("WAVEfmt ".utf8)); u32(16)
        u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        data.append(Data("data".utf8)); u32(bytes)
        return data
    }
    private struct Failure: Error, CustomStringConvertible { let description: String; init(_ message: String) { description = message } }
}
