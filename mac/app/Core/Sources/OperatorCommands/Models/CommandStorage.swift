import Foundation
import OperatorCore

/// `state/commands.json`: the three command keys (`operator.routines.v1`, `operator.commandHistory.v1`,
/// `operator.customTriggers.v1`), each as JSON. Without a store (tests, the demo) it keeps them in memory.
@MainActor
public final class CommandStorage {
    private let store: StateStore?
    private var state: CommandsState

    public init(store: StateStore?) {
        self.store = store
        state = store?.commands() ?? CommandsState(source: nil, items: [:])
    }

    /// In memory, starting with these values (tests, the demo).
    public init(values: [String: StoredJSON]) {
        store = nil
        state = CommandsState(source: nil, items: values.mapValues(\.compact))
    }

    /// The stored JSON of one key; nil when absent or damaged.
    public func value(_ key: String) -> StoredJSON? { state.value(key) }

    /// Stores one key; throws when the file cannot be written (the value then stays unchanged).
    public func set(_ key: String, _ value: StoredJSON) throws {
        var next = state
        next.items[key] = value.compact
        try store?.save(next)
        state = next
    }
}
