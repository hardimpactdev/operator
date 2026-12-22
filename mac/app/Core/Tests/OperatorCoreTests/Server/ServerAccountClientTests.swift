import Foundation
import Testing
@testable import OperatorCore

/// The device-code sign-in, sign-out, Dictionary calls and transcript upload against a scripted platform.
@Suite("Operator server account")
struct ServerAccountClientTests {
    let platform = "http://192.0.2.7:12332"

    static let code: HelperJSON = [
        "device_code": "dev-123", "user_code": "WDJB-MJHT", "interval": 3, "expires_in": 900,
        "verification_uri_complete": "http://192.0.2.7:12332/device?code=WDJB-MJHT",
    ]

    @Test func signing_in_asks_for_a_code_with_this_macs_key_and_name() async throws {
        let transport = ScriptedTransport { _ in response(200, Self.code) }
        let code = try await ServerAccountClient.test(transport).start(platform: "192.0.2.7:12332")
        #expect(code == SignInCode(deviceCode: "dev-123", userCode: "WDJB-MJHT", page: URL(string: "http://192.0.2.7:12332/device?code=WDJB-MJHT")!,
                                   interval: 3, expiresIn: 900, name: "Nick's MacBook"))
        let request = try #require(transport.requests.first)
        #expect(request.method == .post && request.url.absoluteString == "http://192.0.2.7:12332/api/devices/authorize")
        #expect(request.bearer == nil)
        #expect(request.body == ["name": "Nick's MacBook", "platform": "mac", "device_key": .string(String(repeating: "a", count: 64))])
    }

    @Test func only_an_approval_page_on_the_entered_platform_is_opened() async {
        var body = Self.code
        if case .object(var object) = body { object["verification_uri_complete"] = "https://evil.example/device"; body = .object(object) }
        let answer = body
        let transport = ScriptedTransport { _ in response(200, answer) }
        await #expect(throws: ServerAccountError("Unexpected answer from the platform")) {
            try await ServerAccountClient.test(transport).start(platform: platform)
        }
    }

    @Test func a_refusal_an_unreachable_platform_and_a_bad_address_say_what_happened() async {
        await #expect(throws: ServerAccountError("The platform refused the sign-in (403)")) {
            try await ServerAccountClient.test(ScriptedTransport { _ in response(403, nil) }).start(platform: platform)
        }
        await #expect(throws: ServerAccountError("The platform does not answer at http://192.0.2.7:12332/. Check the address and the network, then try again.")) {
            try await ServerAccountClient.test(ScriptedTransport { _ in throw ScriptedTransport.Unreachable() }).start(platform: platform)
        }
        let transport = ScriptedTransport { _ in response(200, Self.code) }
        await #expect(throws: ServerAccountError("The platform's address must start with http:// or https://")) {
            try await ServerAccountClient.test(transport).start(platform: "ftp://p")
        }
        #expect(transport.requests.isEmpty)
        let noIdentity = ServerAccountClient(transport: transport, tokens: DeviceTokens(store: MemorySecretStore()),
                                             identity: { () throws(ServerAccountError) -> DeviceIdentity in throw ServerAccountError("Cannot read this Mac's identity") })
        await #expect(throws: ServerAccountError("Cannot read this Mac's identity")) { try await noIdentity.start(platform: platform) }
    }

    @Test func polls_say_pending_denied_or_expired() async throws {
        for (error, expected) in [("authorization_pending", SignInPoll.pending), ("slow_down", .pending), ("access_denied", .denied),
                                  ("expired_token", .expired)] {
            let transport = ScriptedTransport { _ in response(400, ["error": .string(error)]) }
            #expect(try await ServerAccountClient.test(transport).poll(platform: platform, deviceCode: "dev-123") == expected)
            #expect(transport.requests.first?.url.absoluteString == "http://192.0.2.7:12332/api/devices/token")
            #expect(transport.requests.first?.body == ["device_code": "dev-123"])
        }
        await #expect(throws: ServerAccountError("Unexpected answer from the platform")) {
            try await ServerAccountClient.test(ScriptedTransport { _ in response(502, nil) }).poll(platform: platform, deviceCode: "d")
        }
    }

    @Test func an_approved_sign_in_puts_the_token_in_the_keychain() async throws {
        let store = MemorySecretStore()
        let transport = ScriptedTransport { _ in
            response(200, ["token": "drd_secret", "user": "Nick", "team": "Acme", "device": ["name": "Nick's MacBook"],
                           "addresses": ["192.0.2.7:12330", "198.51.100.20:12330"]])
        }
        let poll = try await ServerAccountClient.test(transport, store: store).poll(platform: platform, deviceCode: "dev-123")
        #expect(poll == .approved(SignedIn(token: "drd_secret", account: ServerAccount(user: "Nick", team: "Acme", device: "Nick's MacBook"),
                                           address: "192.0.2.7:12330")))
        #expect(store.value(service: "com.nckrtl.operator.server", account: "device-token") == "drd_secret")
    }

    @Test func a_keychain_that_refuses_fails_the_sign_in() async {
        let store = MemorySecretStore()
        store.failWrites = "denied"
        let transport = ScriptedTransport { _ in response(200, ["token": "drd_secret", "addresses": ["gpuhost:12330"]]) }
        await #expect(throws: ServerAccountError("Could not save the sign-in to the Keychain: denied")) {
            try await ServerAccountClient.test(transport, store: store).poll(platform: platform, deviceCode: "d")
        }
    }

    @Test func signing_out_tells_the_platform_and_forgets_the_token_even_offline() async {
        let store = MemorySecretStore()
        try? DeviceTokens(store: store).save("drd_secret")
        let transport = ScriptedTransport { _ in response(200, nil) }
        await ServerAccountClient.test(transport, store: store).signOut(platform: platform)
        #expect(transport.requests.map(\.url.absoluteString) == ["http://192.0.2.7:12332/api/devices/sign-out"])
        #expect(transport.requests.first?.bearer == "drd_secret")
        #expect(store.keys.isEmpty)

        try? DeviceTokens(store: store).save("drd_secret")
        await ServerAccountClient.test(ScriptedTransport { _ in throw ScriptedTransport.Unreachable() }, store: store).signOut(platform: platform)
        #expect(store.keys.isEmpty)
    }

    @Test func failures_and_401_responses_keep_the_saved_token() async throws {
        let store = MemorySecretStore()
        let tokens = DeviceTokens(store: store)
        try tokens.save("saved")
        for status in [401, 403, 500] {
            let client = ServerAccountClient.test(ScriptedTransport { _ in response(status, nil) }, store: store)
            _ = try? await client.dictionary(address: "gpuhost:12330", token: "saved", .list(since: nil))
            _ = try? await client.start(platform: platform)
            _ = try? await client.poll(platform: platform, deviceCode: "failed")
            #expect(tokens.read() == "saved")
        }
        let offline = ServerAccountClient.test(ScriptedTransport { _ in throw ScriptedTransport.Unreachable() }, store: store)
        _ = try? await offline.start(platform: "edited.example")
        _ = try? await offline.dictionary(address: "edited.example:12330", token: "saved", .list(since: nil))
        #expect(tokens.read() == "saved")
    }

    @Test func missing_discovery_cannot_overwrite_a_saved_sign_in() async throws {
        let store = MemorySecretStore()
        let tokens = DeviceTokens(store: store)
        try tokens.save("saved")
        let client = ServerAccountClient.test(ScriptedTransport { _ in response(200, ["token": "new", "addresses": []]) }, store: store)
        await #expect(throws: ServerAccountError.self) { try await client.poll(platform: platform, deviceCode: "bad") }
        #expect(tokens.read() == "saved")
    }

    @Test func delayed_sign_out_cannot_erase_a_newer_token() async throws {
        let store = MemorySecretStore()
        let tokens = DeviceTokens(store: store)
        try tokens.save("old")
        let client = ServerAccountClient.test(ScriptedTransport { request in
            #expect(request.bearer == "old")
            #expect(tokens.read() == nil)
            try tokens.save("new")
            return response(200, nil)
        }, store: store)
        await client.signOut(platform: platform)
        #expect(tokens.read() == "new")
    }

    @Test func dictionary_calls_go_to_the_openai_port_with_the_token() async throws {
        let transport = ScriptedTransport { _ in response(200, ["words": [], "now": 5]) }
        let client = ServerAccountClient.test(transport)
        _ = try await client.dictionary(address: "192.0.2.7:12330", token: " drd ", .list(since: nil))
        _ = try await client.dictionary(address: "192.0.2.7:12330", token: "drd", .list(since: 1_760_000_000_123))
        _ = try await client.dictionary(address: "192.0.2.7:12330", token: "drd", .list(since: 1.5))
        _ = try await client.dictionary(address: "192.0.2.7:12330", token: "drd", .put(id: "0B6F7C3E-8D1A-4C2B-9E4F-1A2B3C4D5E6F", word: "Operator"))
        _ = try await client.dictionary(address: "192.0.2.7:12330", token: "drd", .delete(id: "0b6f7c3e-8d1a-4c2b-9e4f-1a2b3c4d5e6f"))
        let requests = transport.requests
        #expect(requests.map(\.url.absoluteString) == [
            "http://192.0.2.7:12331/v1/dictionary",
            "http://192.0.2.7:12331/v1/dictionary?since=1760000000123",
            "http://192.0.2.7:12331/v1/dictionary?since=1.5",
            "http://192.0.2.7:12331/v1/dictionary/0b6f7c3e-8d1a-4c2b-9e4f-1a2b3c4d5e6f",
            "http://192.0.2.7:12331/v1/dictionary/0b6f7c3e-8d1a-4c2b-9e4f-1a2b3c4d5e6f",
        ])
        #expect(requests.map(\.method) == [.get, .get, .get, .put, .delete])
        #expect(requests.allSatisfy { $0.bearer == "drd" })
        // Only a generic word is shared with the phone.
        #expect(requests[3].body == ["word": "Operator", "apps": []])
        await #expect(throws: ServerAccountError("Cannot reach the Operator server.")) {
            try await ServerAccountClient.test(ScriptedTransport { _ in throw ScriptedTransport.Unreachable() })
                .dictionary(address: "gpuhost:12330", token: "t", .list(since: nil))
        }
    }

    @Test("signed-in dictation sends its final text and destination; commands stay local (warmup.test.tsx)")
    func transcripts_go_to_the_platforms_history() async throws {
        let store = MemorySecretStore()
        try DeviceTokens(store: store).save("drd_device")
        let transport = ScriptedTransport { _ in response(201, ["id": 1]) }
        let run = DictationRunRecord(id: "r1", mode: .dictation, model: "cohere-transcribe", text: "Finished transcript", seconds: 0.4, duration: 12,
                                     language: "en", created: "2026-10-13T09:00:00.000Z", appId: "com.apple.Safari", appName: "Safari")
        try await ServerAccountClient.test(transport, store: store).upload(platform: "http://platform.test", TranscriptUpload(run))
        let request = try #require(transport.requests.first)
        #expect(request.url.absoluteString == "http://platform.test/api/devices/transcripts")
        #expect(request.bearer == "drd_device")
        #expect(request.body == ["source_id": "r1", "text": "Finished transcript", "created_at": "2026-10-13T09:00:00.000Z",
                                 "application": "Safari", "application_id": "com.apple.Safari", "language": "en",
                                 "audio_seconds": 12, "transcription_seconds": 0.4])
        var unknown = run
        unknown.appId = nil; unknown.appName = nil
        #expect(TranscriptUpload(unknown).json["application"] == .null)

        await #expect(throws: ServerAccountError("Could not save the transcript (500)")) {
            try await ServerAccountClient.test(ScriptedTransport { _ in response(500, nil) }, store: store).upload(platform: "http://platform.test", TranscriptUpload(run))
        }
        await #expect(throws: ServerAccountError("Sign in to use the server.")) {
            try await ServerAccountClient.test(transport).upload(platform: "http://platform.test", TranscriptUpload(run))
        }
    }
}
