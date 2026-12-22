/// Timing for Dictionary pulls. Connection events and edits can bring the next pass forward.
public struct DictionarySyncSchedule: Sendable {
    public static let interval: Double = 600
    public private(set) var failures = 0
    public init() {}
    public mutating func succeeded(connected: Bool) -> Double? {
        failures = 0
        return connected ? Self.interval : nil
    }
    public mutating func failed() -> Double {
        failures = min(failures + 1, 9)
        return min(Double(1 << failures), 300)
    }
}
