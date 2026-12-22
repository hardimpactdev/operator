import Foundation

/// `helpers.log` in the app data folder: the helpers' stderr lines (server connection changes,
/// fallbacks, errors, recording ends; never transcripts) and their unexpected exits, each with the
/// UTC time. A dictation that vanished leaves a trace here. Past 1 MB the log moves to
/// `helpers.log.1` (port of src-tauri/src/helper_log.rs).
public struct HelperLog: Sendable {
    public static let limit: UInt64 = 1 << 20
    private static let writeLock = NSLock()

    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public var url: URL { directory.appendingPathComponent("helpers.log") }

    public func append(_ engine: String, _ text: String, at date: Date = Date()) {
        Self.writeLock.lock(); defer { Self.writeLock.unlock() }
        let path = url.path
        if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? UInt64, size > Self.limit {
            let old = directory.appendingPathComponent("helpers.log.1").path
            _ = rename(path, old)
        }
        let line = Data("\(Self.timestamp(date)) \(engine): \(text)\n".utf8)
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    /// UTC, to the millisecond: 2026-10-04T18:30:05.123Z.
    public static func timestamp(_ date: Date) -> String {
        let millis = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
        let seconds = millis >= 0 ? millis / 1000 : (millis - 999) / 1000
        let days = seconds >= 0 ? seconds / 86_400 : (seconds - 86_399) / 86_400
        let rest = seconds - days * 86_400
        // Days to a civil date (Howard Hinnant's algorithm).
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        func pad(_ value: Int64, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))T\(pad(rest / 3600, 2)):\(pad(rest / 60 % 60, 2)):\(pad(rest % 60, 2)).\(pad(millis - seconds * 1000, 3))Z"
    }
}
