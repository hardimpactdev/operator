import Foundation

/// Restarts a helper that stops on its own after 0.5, 2 and 5 s. A fourth stop within a minute
/// gives up until Retry, so a helper that crashes at startup cannot loop (port of
/// src-tauri/src/supervisor.rs). Times are seconds on any monotonic clock.
public struct HelperRestartPolicy: Sendable, Equatable {
    public static let window: Double = 60
    public static let backoff: [Double] = [0.5, 2, 5]

    public enum Decision: Sendable, Equatable {
        case restart(after: Double)
        case giveUp
    }

    private var exits: [Double] = []
    /// A restart is scheduled.
    public var restarting = false
    /// Gave up: requests fail until Retry.
    public var failed = false
    public let backoff: [Double]

    public init(backoff: [Double] = HelperRestartPolicy.backoff) { self.backoff = backoff }

    /// An unexpected stop at `now`.
    public mutating func exited(at now: Double) -> Decision {
        exits.removeAll { now - $0 > Self.window }
        exits.append(now)
        if exits.count > backoff.count {
            failed = true
            restarting = false
            return .giveUp
        }
        restarting = true
        return .restart(after: backoff[exits.count - 1])
    }

    public mutating func reset() {
        exits.removeAll()
        restarting = false
        failed = false
    }

    /// What the user reads when a helper keeps stopping.
    public static func failureMessage(_ engine: HelperEngine, stops: Int = backoff.count + 1) -> String {
        "\(engine.displayName) stopped \(stops) times within a minute. Click Retry to start it again."
    }
}
