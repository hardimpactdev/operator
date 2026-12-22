import Foundation

/// The request a long-running load reports under. A download started for one `loadCleanup` keeps
/// running when a newer one asks for the same model (the other engine): its progress must then carry
/// the newer request's ID, or the app drops it as stale. Read from the download thread.
final class ActiveRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    var id: String? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); defer { lock.unlock() }; value = newValue }
    }

    /// `fields` with the active request's ID (JSON null without one).
    func tagged(_ fields: [String: Any]) -> [String: Any] {
        fields.merging(["requestId": id as Any? ?? NSNull()]) { $1 }
    }
}
