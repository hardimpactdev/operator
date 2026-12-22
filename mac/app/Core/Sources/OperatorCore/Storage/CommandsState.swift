import Foundation

/// `state/commands.json`: the voice-command data, verbatim: storage key → the stored string
/// (JSON text), as `src/routines/` reads it.
public struct CommandsState: Sendable, Hashable, Codable {
    /// Where the data was imported from; nil for data Operator wrote itself.
    public var source: String?
    public var items: [String: String]

    public init(source: String?, items: [String: String]) { self.source = source; self.items = items }

    /// The stored JSON of one key, parsed; nil when absent or damaged.
    public func value(_ key: String) -> StoredJSON? { items[key].flatMap(StoredJSON.parse) }
}
