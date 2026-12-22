import Foundation
import OperatorCore
import Security

/// Generic passwords in the login Keychain. A read can block while macOS asks the user; call it off
/// the main actor.
public struct KeychainSecretStore: SecretStore {
    public init() {}

    fileprivate func query(_ service: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func read(service: String, account: String) -> Data? {
        var query = query(service, account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    public func write(_ data: Data, service: String, account: String) throws(ServerAccountError) {
        let status = SecItemUpdate(query(service, account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Self.error(status) }
        var item = query(service, account)
        item[kSecValueData as String] = data
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw Self.error(added) }
    }

    public func delete(service: String, account: String) {
        SecItemDelete(query(service, account) as CFDictionary)
    }

    private static func error(_ status: OSStatus) -> ServerAccountError {
        ServerAccountError((SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)")
    }
}

/// Dedicated, non-synchronizing login Keychain item. Serialize reads and
/// mutations off the main actor. A failed update never deletes an existing key.
public actor OpenAIKeychain: OpenAIKeyStore {
    private let store = KeychainSecretStore()
    private let service: String
    private let account = "transcription-api-key"

    public init() { service = ProductIdentity.bundleID + ".openai" }
    init(testID: UUID) { service = ProductIdentity.bundleID + ".tests." + testID.uuidString }

    public func readKey() throws -> String? {
        var query = store.query(service, account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data,
              let value = String(data: bytes, encoding: .utf8) else { throw OpenAIError.keychain }
        return value
    }

    public func saveKey(_ key: String) throws {
        let value = try OpenAIClient.validate(key)
        do { try store.write(Data(value.utf8), service: service, account: account) }
        catch { throw OpenAIError.keychain }
    }

    public func removeKey() throws {
        let status = SecItemDelete(store.query(service, account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw OpenAIError.keychain }
    }
}
