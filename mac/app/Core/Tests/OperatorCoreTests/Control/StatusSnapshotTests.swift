import Foundation
import Testing
@testable import OperatorCore

// The /status contract: Tests/Fixtures/status holds snapshots from the Tauri app (idle.json was
// read from a live Operator; recording.json and server.json follow src/App.tsx's publish_status).
@Suite struct StatusSnapshotTests {
    static let fixtures = ["idle", "recording", "server"]

    /// Every key path and its JSON type ("null" kept apart). Free-form worker objects
    /// (`lastPauseTranscription`, `lastRoute`) count as one value.
    static func shape(_ value: ControlJSON, path: String = "", into result: inout [String: String]) {
        let freeForm = ["lastPauseTranscription", "lastRoute"]
        switch value {
        case .object(let object) where !freeForm.contains(path):
            result[path.isEmpty ? "." : path] = "object"
            for (key, child) in object { shape(child, path: path.isEmpty ? key : "\(path).\(key)", into: &result) }
        case .object: result[path] = "object"
        case .array: result[path] = "array"
        case .null: result[path] = "null"
        case .bool: result[path] = "boolean"
        case .int, .double: result[path] = "number"
        case .string: result[path] = "string"
        }
    }
    static func shape(_ value: ControlJSON) -> [String: String] {
        var result: [String: String] = [:]
        shape(value, into: &result)
        return result
    }

    @Test(arguments: fixtures) func fixtures_decode_and_encode_unchanged(_ name: String) throws {
        let data = try statusFixture(name)
        let snapshot = try JSONDecoder().decode(StatusSnapshot.self, from: data)
        let encoded = try JSONEncoder().encode(snapshot)
        #expect(ControlJSON.parse(encoded) == ControlJSON.parse(data))
        #expect(Self.shape(ControlJSON.parse(encoded)!) == Self.shape(ControlJSON.parse(data)!))
    }

    /// A snapshot built in Swift, every optional filled, has the fixtures' keys and types.
    @Test func a_full_snapshot_has_the_fixture_keys_and_types() throws {
        let snapshot = StatusSnapshot(
            status: .ready, commandActive: false, cancelledAt: 1_791_796_360_467, model: "cohere-transcribe", loaded: "cohere-transcribe",
            queued: false, autoPaste: true, pauseTranscription: true, pausePreparedSeconds: 1.5,
            lastPauseTranscription: ["segments": 2, "preparedSeconds": 1.5], microphone: true,
            lastScreenContext: .init(tokens: 10, promptTokens: 8, reason: "unavailable", source: "Screen Recording permission required"),
            postProcessing: .init(model: "qwen35-4b", state: "ready"), termFix: true, languageDetector: "whisper", language: "en",
            lastRoute: ["model": "cohere-transcribe", "language": "en", "source": "stop"],
            server: .init(state: "ready", name: "gpuhost", latency: 14, error: "x"), error: "x")
        let encoded = try #require(ControlJSON.parse(snapshot.body(keyboard: KeyboardStatus(accessibility: true, inputMonitoring: true, hotkey: true, secureInput: false))))
        var expected = Self.shape(try #require(ControlJSON.parse(try statusFixture("server"))))
        // Fixture nulls that this snapshot fills.
        for (path, type) in ["cancelledAt": "number", "loaded": "string", "error": "string", "server.error": "string"] where expected[path] == "null" {
            expected[path] = type
        }
        #expect(Self.shape(encoded) == expected)
        // Same top-level keys in every fixture.
        for name in Self.fixtures {
            guard case .object(let fixture)? = ControlJSON.parse(try statusFixture(name)), case .object(let ours) = encoded else { Issue.record("\(name)"); continue }
            #expect(Set(fixture.keys) == Set(ours.keys), "\(name)")
        }
    }

    @Test func empty_values_are_null_not_missing() throws {
        let snapshot = StatusSnapshot(status: .idle, model: "cohere-transcribe", microphone: false,
                                      postProcessing: .init(model: "none", state: "off"), language: "auto", server: .init(state: "connecting"))
        guard case .object(let json)? = ControlJSON.parse(try JSONEncoder().encode(snapshot)) else { Issue.record("no object"); return }
        for key in ["cancelledAt", "loaded", "lastPauseTranscription", "lastScreenContext", "lastRoute", "error"] {
            #expect(json[key] == .null, "\(key)")
        }
        #expect(json["server"] == ["state": "connecting", "name": nil, "latency": nil, "error": nil])
        #expect(json["keyboard"] == nil)
        // lastScreenContext.source stays out when unknown, as JSON.stringify left it out.
        let context = try JSONEncoder().encode(StatusSnapshot.ScreenContext(tokens: 0, promptTokens: 0, reason: "off"))
        #expect(ControlJSON.parse(context) == ["tokens": 0, "promptTokens": 0, "reason": "off"])
    }

    @Test func keyboard_status_has_the_tauri_keys() throws {
        let keyboard = KeyboardStatus(accessibility: true, inputMonitoring: false, hotkey: true, secureInput: false,
                                      escapeShortcut: .init(registered: true, error: 0), shortcutHotkey: .init(registered: false, error: -9878))
        #expect(ControlJSON.parse(try JSONEncoder().encode(keyboard)) == [
            "type": "keyboardPermissions", "engine": "native", "accessibility": true, "inputMonitoring": false, "hotkey": true,
            "secureInput": false, "escapeShortcut": ["registered": true, "error": 0], "shortcutHotkey": ["registered": false, "error": -9878],
        ])
        let fixture = try JSONDecoder().decode(StatusSnapshot.self, from: statusFixture("idle"))
        #expect(fixture.keyboard?.type == "keyboardPermissions")
    }

    @Test func the_starting_answer() {
        let body = ControlJSON.parse(StatusSnapshot.startingBody(keyboard: .unknown))
        #expect(body?["status"] == "starting")
        #expect(body?["keyboard"]?["accessibility"] == false)
    }
}
