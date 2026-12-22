import Foundation
import Testing
@testable import OperatorCore

/// server_account.rs `platform_addresses`, and `guessPlatform` from warmup.test.tsx.
@Suite("Operator server addresses")
struct ServerAddressesTests {
    @Test func platform_addresses() throws {
        #expect(try ServerAddresses.platform("192.0.2.7:12332").absoluteString == "http://192.0.2.7:12332/")
        #expect(try ServerAddresses.platform("https://product.example/").absoluteString == "https://product.example/")
        #expect(try ServerAddresses.platform("  http://192.0.2.7:12332//  ").absoluteString == "http://192.0.2.7:12332/")
        #expect(throws: ServerAccountError("The platform's address must start with http:// or https://")) { try ServerAddresses.platform("ftp://product.example") }
        #expect(throws: ServerAccountError("Enter the platform's address, e.g. https://operator.example.com")) { try ServerAddresses.platform("") }
        #expect(try ServerAddresses.platform("operator.example.com").absoluteString == "https://operator.example.com/", "a bare name means https")
        let base = try ServerAddresses.platform("http://192.0.2.7:12332")
        #expect(try ServerAddresses.endpoint(base, "/api/devices/token").absoluteString == "http://192.0.2.7:12332/api/devices/token")
        // An absolute path replaces the platform's own path.
        #expect(try ServerAddresses.endpoint(ServerAddresses.platform("http://p.test/sub"), "/api/devices/token").absoluteString == "http://p.test/api/devices/token")
    }

    @Test func the_dictionary_lives_on_the_engines_openai_port() throws {
        #expect(try ServerAddresses.dictionaryBase("192.0.2.7:12330").absoluteString == "http://192.0.2.7:12331/")
        #expect(try ServerAddresses.dictionaryBase("wss://product.example:443").absoluteString == "https://product.example/")
        #expect(try ServerAddresses.dictionaryBase("ws://gpuhost:9000/v1").absoluteString == "http://gpuhost:9000/")
        #expect(throws: ServerAccountError("Sign in to use the server.")) { try ServerAddresses.dictionaryBase(" , ") }
        #expect(throws: ServerAccountError("The server address needs a host and a port.")) { try ServerAddresses.dictionaryBase("gpuhost") }
        #expect(throws: ServerAccountError("The server address needs a host and a port.")) { try ServerAddresses.dictionaryBase(":12330") }
    }

    @Test func lists_are_only_accepted_by_the_legacy_migration() throws {
        #expect(ServerAddresses.legacyFirst(" 192.0.2.7:12330, 198.51.100.20:12330") == "192.0.2.7:12330")
        #expect(throws: ServerAccountError.self) { try ServerAddresses.dictionaryBase("a:12330,b:12330") }
        #expect(throws: ServerAccountError.self) { try ServerAddresses.platform("http://a:12332,http://b:12332") }
        let original: [String: StoredJSON] = ["enabled": .bool(true), "addresses": .string("a:12330, b:12330"), "platform": .string("http://a:12332"),
                                              "token": .string(""), "account": .object(["user": .string("Nick"), "team": .string("Rivera"), "device": .string("Mac")])]
        var settings = ServerSettings(json: original)
        #expect(settings.address == "a:12330" && settings.platform == "http://a:12332")
        let account = settings.account
        settings.platform = "http://edited:12332"
        settings.address = "edited:12330"
        settings.enabled = false
        let saved = ServerSettings(json: settings.json)
        #expect(saved.account == account && saved.token == "")
        #expect(saved.json["addresses"] == nil && saved.json["address"] == .string("edited:12330"))
        let legacyToken = ServerSettings(json: ["addresses": .string("a:1,b:2"), "token": .string("legacy-secret")])
        #expect(legacyToken.token == "legacy-secret" && legacyToken.address == "a:1")
    }

    @Test func word_ids_are_uuids() throws {
        #expect(ServerAddresses.isUUID("0b6f7c3e-8d1a-4c2b-9e4f-1a2b3c4d5e6f"))
        #expect(!ServerAddresses.isUUID("not-a-uuid"))
        #expect(try ServerAddresses.dictionaryPath(.list(since: nil)) == "/v1/dictionary")
        #expect(try ServerAddresses.dictionaryPath(.delete(id: " 0B6F7C3E-8D1A-4C2B-9E4F-1A2B3C4D5E6F ")) == "/v1/dictionary/0b6f7c3e-8d1a-4c2b-9e4f-1a2b3c4d5e6f")
        #expect(throws: ServerAccountError("The word id must be a UUID.")) { try ServerAddresses.dictionaryPath(.put(id: "../admin", word: "x")) }
    }

    @Test func the_platform_is_guessed_from_the_engines_address() {
        #expect(ServerAddresses.guessPlatform("192.0.2.7:12330") == "http://192.0.2.7:12332")
        #expect(ServerAddresses.guessPlatform("ws://gpuhost:12330/v1") == "http://gpuhost:12332")
        #expect(ServerAddresses.guessPlatform("") == "")
    }

    @Test func origins_fill_in_default_ports() throws {
        #expect(ServerAddresses.origin(URL(string: "http://P.test/device?code=1")!) == "http://p.test:80")
        #expect(ServerAddresses.origin(URL(string: "https://p.test:443/")!) == ServerAddresses.origin(URL(string: "https://p.test/")!))
        #expect(ServerAddresses.origin(URL(string: "http://p.test:12332/")!) != ServerAddresses.origin(URL(string: "http://p.test/")!))
    }
}

/// server_account.rs `device_key_is_stable_and_hashed`, with a fixed UUID.
@Suite("Operator server device identity")
struct DeviceIdentityTests {
    @Test func the_key_is_a_salted_hash_of_the_hardware_uuid() {
        let uuid = "12345678-ABCD-4EF0-9123-456789ABCDEF"
        // A new salt would make every Mac a new device.
        #expect(DeviceIdentity.salt == "operator-device-v1:")
        let key = DeviceIdentity.key(hardwareUUID: uuid)
        #expect(key == "8a0bf0da12e19163d593bad58de47b5c7b8f109cfadb01cc4bd0ad2d4bea7f86")
        #expect(key == DeviceIdentity.key(hardwareUUID: uuid))
        #expect(key.count == 64 && !key.contains("-"), "the raw UUID never leaves the Mac")
    }

    @Test func a_mac_without_a_name_is_called_mac() {
        #expect(DeviceIdentity(hardwareUUID: "x", computerName: "  Nick's MacBook \n").name == "Nick's MacBook")
        #expect(DeviceIdentity(hardwareUUID: "x", computerName: " ").name == "Mac")
        #expect(DeviceIdentity(hardwareUUID: "x", computerName: nil).name == "Mac")
    }
}

/// The Keychain token, behind `SecretStore`.
@Suite("Operator server device token")
struct DeviceTokensTests {
    let own = MemorySecretStore.key(DeviceTokens.service, DeviceTokens.account)

    @Test func the_token_lives_under_operators_service() throws {
        #expect(DeviceTokens.service == "com.nckrtl.operator.server")
        #expect(DeviceTokens.account == "device-token")
        let store = MemorySecretStore()
        let tokens = DeviceTokens(store: store)
        #expect(tokens.read() == nil)
        try tokens.save("drd_device")
        #expect(tokens.read() == "drd_device")
        #expect(store.keys == [own])
    }

    @Test func an_empty_item_is_no_sign_in() {
        #expect(DeviceTokens(store: MemorySecretStore([own: Data()])).read() == nil)
    }

    @Test func signing_out_forgets_the_token() throws {
        let store = MemorySecretStore([own: Data("a".utf8)])
        DeviceTokens(store: store).forget()
        #expect(store.keys.isEmpty)
    }

    @Test func a_keychain_that_refuses_says_so() {
        let store = MemorySecretStore()
        store.failWrites = "User interaction is not allowed."
        #expect(throws: ServerAccountError("Could not save the sign-in to the Keychain: User interaction is not allowed.")) {
            try DeviceTokens(store: store).save("drd")
        }
    }
}
