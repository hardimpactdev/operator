import Foundation
import CryptoKit

@main struct RecordingArchiveChecks {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func dir(_ id: String) -> URL {
            let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
            return root.appendingPathComponent("state/transcription-archive/" + key)
        }
        var results: [(String, String)] = []
        let writer = RecordingArchive(root: root) { id, status, _ in results.append((id, status)) }
        let a: [Int16] = [1, -2, 32767, -32768], b: [Int16] = [100, 200]
        writer.begin("a"); writer.begin("b")
        writer.append("a", samples: a); writer.append("b", samples: b)
        writer.append("a", samples: a)
        writer.finish("b"); writer.finish("a"); writer.drain()
        let first = try Data(contentsOf: dir("a").appendingPathComponent("audio.wav"))
        let second = try Data(contentsOf: dir("b").appendingPathComponent("audio.wav"))
        precondition(first == RecordingArchive.header(bytes: 16) + (a + a).withUnsafeBytes { Data($0) })
        precondition(second == RecordingArchive.header(bytes: 4) + b.withUnsafeBytes { Data($0) })
        precondition(results.count == 2 && results.allSatisfy { $0.1 == "saved" })
        let restarted = RecordingArchive(root: root) { _, _, _ in }
        restarted.begin("c"); restarted.append("c", samples: b); restarted.finish("c", discard: true); restarted.drain()
        precondition(!FileManager.default.fileExists(atPath: dir("c").appendingPathComponent("audio.wav").path))
        let retained = try Data(contentsOf: dir("a").appendingPathComponent("audio.wav"))
        precondition(retained == first)
        writer.begin("deleted"); writer.append("deleted", samples: a); writer.drain()
        FileManager.default.createFile(atPath: dir("deleted").appendingPathComponent("deleted").path, contents: Data())
        writer.finish("deleted"); writer.drain()
        precondition(!FileManager.default.fileExists(atPath: dir("deleted").appendingPathComponent("audio.wav").path))
        try FileManager.default.createSymbolicLink(at: dir("unsafe"), withDestinationURL: root)
        writer.begin("unsafe"); writer.append("unsafe", samples: a); writer.finish("unsafe"); writer.drain()
        precondition(results.last?.1 == "failed")
        precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("audio.partial").path))
        precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("error.txt").path))
        let mode = try FileManager.default.attributesOfItem(atPath: dir("a").appendingPathComponent("audio.wav").path)[.posixPermissions] as? Int
        precondition(mode == 0o600)
        print("Recording archive: exact full PCM, concurrent sessions, restart retention, cancellation, deletion race, failed/unsafe save and private permissions passed")
    }
}
