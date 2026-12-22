import Foundation

/// Generic passwords by service and account: the login Keychain in the app (OperatorPlatform's
/// `KeychainSecretStore`), a dictionary in tests. Calls may block (macOS can ask the user whether
/// Operator may read an item), so call them off the main actor.
public protocol SecretStore: Sendable {
    func read(service: String, account: String) -> Data?
    func write(_ data: Data, service: String, account: String) throws(ServerAccountError)
    func delete(service: String, account: String)
}

/// The signed-in device token (`drd_…`): in the Keychain, never in the settings file
/// (`server_account.rs` `store_token`, `read_token`, `server_sign_out`).
public struct DeviceTokens: Sendable {
    public static let service = ProductIdentity.keychainService
    public static let account = "device-token"

    public let store: any SecretStore

    public init(store: any SecretStore) { self.store = store }

    /// The stored token, or nil when this Mac is not signed in.
    public func read() -> String? {
        guard let bytes = store.read(service: Self.service, account: Self.account) else { return nil }
        guard let token = String(data: bytes, encoding: .utf8), !token.isEmpty else { return nil }
        return token
    }

    public func save(_ token: String) throws(ServerAccountError) {
        do {
            try store.write(Data(token.utf8), service: Self.service, account: Self.account)
        } catch {
            throw ServerAccountError("Could not save the sign-in to the Keychain: \(error.message)")
        }
    }

    /// Signed out: the Keychain forgets the token.
    public func forget() {
        store.delete(service: Self.service, account: Self.account)
    }
}

/// A `SecretStore` in memory, for tests and the demo.
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    /// Writes fail with this message (a locked or refusing Keychain).
    public var failWrites: String?

    public init(_ items: [String: Data] = [:]) { self.items = items }

    public static func key(_ service: String, _ account: String) -> String { "\(service)|\(account)" }

    public var keys: Set<String> { lock.withLock { Set(items.keys) } }
    public func value(service: String, account: String) -> String? {
        lock.withLock { items[Self.key(service, account)].flatMap { String(data: $0, encoding: .utf8) } }
    }

    public func read(service: String, account: String) -> Data? { lock.withLock { items[Self.key(service, account)] } }

    public func write(_ data: Data, service: String, account: String) throws(ServerAccountError) {
        if let failWrites = lock.withLock({ self.failWrites }) { throw ServerAccountError(failWrites) }
        lock.withLock { items[Self.key(service, account)] = data }
    }

    public func delete(service: String, account: String) {
        _ = lock.withLock { items.removeValue(forKey: Self.key(service, account)) }
    }
}
