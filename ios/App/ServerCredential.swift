import Foundation
import Observation
import Security

/// The device bearer is usable by the recording app after first unlock, including in the background.
@MainActor @Observable
final class ServerCredential {
    static let shared = ServerCredential()
    private struct Entry: Codable {
        let address: String
        let token: String
    }
    private var entry: Entry?
    private let defaults = UserDefaults.standard
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: ProductIdentity.appBundleID, kSecAttrAccount as String: "server.token"]
    }
    var token: String {
        entry?.address == defaults.string(forKey: "server.address") ? entry?.token ?? "" : ""
    }

    private init() { reload() }

    func reload() {
        let address = defaults.string(forKey: "server.address") ?? ""
        #if DEBUG
        if let override = defaults.volatileDomain(forName: UserDefaults.argumentDomain)["server.token"] as? String {
            entry = Entry(address: address, token: override)
            return
        }
        #endif
        if let legacy = defaults.string(forKey: "server.token"), !legacy.isEmpty {
            entry = Entry(address: address, token: legacy)
            // A locked or unavailable Keychain must leave the existing install signed in.
            try? save(legacy, for: address)
            return
        }
        var lookup = query
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { entry = nil }
        if status == errSecSuccess, let data = result as? Data {
            entry = try? JSONDecoder().decode(Entry.self, from: data)
        }
    }

    func save(_ token: String, for address: String) throws {
        let next = Entry(address: address, token: token)
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(next),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        defaults.removeObject(forKey: "server.token")
        entry = next
    }

    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        defaults.removeObject(forKey: "server.token")
        entry = nil
    }
}
