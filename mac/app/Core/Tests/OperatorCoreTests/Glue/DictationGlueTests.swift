import Foundation
import Testing
@testable import OperatorCore

@Suite("Glue between the coordinator, stores, keyboard and Local API")
struct DictationGlueTests {
    @Test func settings_map_to_the_coordinator() {
        var settings = Settings()
        settings.recordingSounds = false
        settings.microphone = "mic-1"
        settings.streamText = true
        settings.rewrite = false
        settings.layout = .everywhere
        settings.screenContext = true
        settings.server.enabled = true
        settings.server.address = "10.0.0.1:12330"
        settings.server.token = "abc"
        settings.server.platform = "http://p"
        let mapped = DictationSettings(settings, dictionaryEnabled: false, memoryBytes: 64 << 30)
        #expect(mapped.recordingSounds == false)
        #expect(mapped.microphone == "mic-1")
        #expect(mapped.streamText && mapped.screenContext && !mapped.rewrite)
        #expect(mapped.layout == .everywhere)
        #expect(mapped.layoutApps == ["com.apple.mail", "net.whatsapp.WhatsApp"])
        #expect(!mapped.dictionaryEnabled)
        #expect(mapped.postProcessing == "qwen35-4b")
        #expect(mapped.server == DictationServerSettings(enabled: true, address: "10.0.0.1:12330", token: "abc", platform: "http://p", signedIn: false))
        #expect(mapped.shortcutStartHint == "Double-tap right ⌥")
        // Fixed values keep their defaults.
        #expect(mapped.autoPaste && mapped.pauseTranscription && mapped.termFix && mapped.language == "auto")
    }

    @Test func eight_gigabyte_macs_get_no_post_processing() {
        #expect(DictationSettings(Settings(), dictionaryEnabled: true, memoryBytes: 8 << 30).postProcessing == "none")
        #expect(DictationSettings(Settings(), dictionaryEnabled: true, memoryBytes: 16 << 30).postProcessing == "qwen35-4b")
    }

    @Test func a_signed_in_device_uses_its_keychain_token() {
        var settings = Settings()
        settings.server.enabled = true
        settings.server.address = "a:1"
        settings.server.token = "typed"
        settings.server.platform = "http://p"
        settings.server.account = ServerAccount(user: "nick", team: "t", device: "mac")
        let mapped = DictationSettings(settings, dictionaryEnabled: true, memoryBytes: 64 << 30, deviceToken: "device")
        #expect(mapped.server.token == "device")
        #expect(mapped.server.signedIn)
        #expect(mapped.server.uploadsTranscripts)
        #expect(DictationSettings(settings, dictionaryEnabled: true, memoryBytes: 64 << 30).server.token == "")
    }

    @Test func the_shortcut_hint_follows_the_shortcut() {
        var settings = Settings()
        settings.shortcut = "off"
        #expect(DictationSettings(settings, dictionaryEnabled: true, memoryBytes: 64 << 30).shortcutStartHint == "Double-tap right ⌥")
        settings.shortcut = "hold:fn"
        #expect(DictationSettings(settings, dictionaryEnabled: true, memoryBytes: 64 << 30).shortcutStartHint == "Hold fn")
    }

    @Test func a_run_record_becomes_a_stored_run() {
        let record = DictationRunRecord(id: "r1", mode: .dictation, model: "cohere-transcribe", text: "Hello", seconds: 0.5,
                                        duration: 2, language: "nl", created: "2026-10-13T09:41:00.000Z",
                                        cleanup: ["model": "qwen35-4b", "seconds": 0.25], termFix: [["heard": "orbet", "term": "Orbit"]],
                                        route: nil, server: nil, appId: "com.apple.mail", appName: "Mail", place: nil, delivery: .notPasted)
        let run = Run(record)
        #expect(run.id == "r1" && run.text == "Hello" && run.mode == .dictation && run.language == "nl")
        #expect(run.seconds == 0.5 && run.duration == 2 && run.appName == "Mail" && run.delivery == .notPasted)
        #expect(run.cleanup == .object(["model": .string("qwen35-4b"), "seconds": .double(0.25)]))
        #expect(run.termFix == .array([.object(["heard": .string("orbet"), "term": .string("Orbit")])]))
        // Whole numbers stay integers, as JavaScript stored them.
        #expect(run.stored["duration"] == .int(2))
    }

    @Test func gestures_map_by_name() {
        for gesture in [KeyboardGesture.double, .single, .toggle, .holdStart, .holdEnd, .holdCancel, .submit, .commandChord] {
            #expect(DictationGesture(gesture).rawValue == gesture.rawValue)
        }
        #expect(DictationGesture(.cancel) == .escape)
    }

    @Test func activation_and_fast_start_record() {
        let activation = DictationActivation(armable: true, voiceCommands: false, sounds: false, microphone: "m", screenContext: true, pauseTranscription: true)
        let snapshot = ActivationSnapshot(activation)
        #expect(snapshot == ActivationSnapshot(armable: true, voiceCommands: false, sounds: false, microphone: "m", screenContext: true, pauseTranscription: true))
        var gate = FastStartGate(snapshot: snapshot)
        let record = gate.begin(.double, at: 12_000)!
        let request = NativeRequest.Record(record)
        #expect(request.source == "hotkey" && request.requestId == record.requestID && request.gestureAt == 12_000)
        #expect(request.sounds == false && request.microphone == "m" && request.screenContext && request.pauseTranscription)
    }

    @MainActor @Test func status_reserves_keys_and_reaches_the_status_board() {
        let h = Harness()
        #expect(KeyReservation(h.c.statusSnapshot) == .none)
        h.loaded(); h.control("start")
        #expect(KeyReservation(h.c.statusSnapshot) == KeyReservation(escape: true, submit: true))
        let snapshot = StatusSnapshot(h.c.statusSnapshot)
        #expect(snapshot.status == .arming)
        #expect(snapshot.loaded == "cohere-transcribe")
        #expect(snapshot.postProcessing.model == "qwen35-4b")
        #expect(snapshot.server == nil)
        #expect(snapshot.language == "auto" && snapshot.languageDetector == "none")
    }

    @Test func status_snapshot_passes_the_free_form_fields() {
        let status = DictationStatus(
            status: .ready, commandActive: false, cancelledAt: 5, model: "cohere-transcribe", loaded: "cohere-transcribe",
            queued: false, autoPaste: true, pauseTranscription: true, pausePreparedSeconds: 1.5,
            lastPauseTranscription: ["windows": 2], microphone: true,
            lastScreenContext: ["tokens": 12, "promptTokens": 40, "reason": "ok", "source": "ax"],
            postProcessingModel: "qwen35-4b", postProcessingState: "ready", cleanupCounts: CleanupCounts(), termFix: true,
            languageDetector: "whisper", language: "auto", lastRoute: ["language": "nl", "probability": 0.9],
            server: ServerConnectionStatus(state: "ready", name: "gpuhost", address: "a", latency: 12, error: nil),
            error: nil)
        let snapshot = StatusSnapshot(status)
        #expect(snapshot.lastPauseTranscription == ["windows": 2])
        #expect(snapshot.lastScreenContext == .init(tokens: 12, promptTokens: 40, reason: "ok", source: "ax"))
        #expect(snapshot.lastRoute == .object(["language": .string("nl"), "probability": .double(0.9)]))
        #expect(snapshot.server == .init(state: "ready", name: "gpuhost", latency: 12, error: nil))
        #expect(snapshot.cancelledAt == 5)
    }

    @Test func control_results_become_replies() {
        #expect(ControlReply(DictationControlResult(code: 202, action: "start", status: "arming")) == .accepted("start", .arming))
        #expect(ControlReply(DictationControlResult(code: 409, status: "transcribing", error: "Operator is busy")) == .busy(.transcribing))
        #expect(ControlReply(DictationControlResult(code: 200, status: "complete", transcribed: true, pasted: true)) == .pasted)
        #expect(ControlReply(DictationControlResult(code: 409, error: "No dictation is active", pasted: false)) == .noActiveDictation)
    }

    @MainActor @Test func the_control_handler_answers_through_the_coordinator() async {
        let h = Harness()
        h.loaded()
        let handler = CoordinatorControlHandler { h.c }
        let start = await handler.handleDictation(DictationRequest(id: "1", action: .start, paste: false, expires: .now + .seconds(3)))
        #expect(start == .accepted("start", .arming))
        let expired = await handler.handleDictation(DictationRequest(id: "2", action: .stop, paste: nil, expires: .now - .milliseconds(1)))
        #expect(expired == .expired)
        #expect(h.c.status == .arming)
        let cancel = await handler.handleDictation(DictationRequest(id: "3", action: .cancel, paste: nil, expires: .now + .seconds(3)))
        #expect(cancel.code == 202)
        let stop = await handler.handleDictation(DictationRequest(id: "4", action: .stopAndWait, paste: nil, expires: .now + .seconds(120)))
        #expect(stop == .noActiveDictation)
        let starting = CoordinatorControlHandler { nil }
        #expect(await starting.handleDictation(DictationRequest(id: "5", action: .toggle, paste: nil, expires: .now + .seconds(3))).code == 503)
    }

    @MainActor @Test func the_relay_fans_out_status() {
        var statuses = 0, activations = 0
        let relay = DictationStatusRelay(status: { _ in statuses += 1 }, activation: { _ in activations += 1 })
        let h = Harness()
        relay.publish(h.c.statusSnapshot)
        relay.publish(h.c.activation)
        #expect(statuses == 1 && activations == 1)
    }
}

@MainActor
@Suite("Transcript history and Dictionary model")
struct StoreModelTests {
    func folder() -> StateStore {
        StateStore(folder: FileManager.default.temporaryDirectory.appending(path: "operator-glue-\(UUID().uuidString)", directoryHint: .isDirectory))
    }

    func record(_ id: String, _ text: String, language: String = "en", mode: DictationRunRecord.Mode = .dictation) -> DictationRunRecord {
        DictationRunRecord(id: id, mode: mode, model: "cohere-transcribe", text: text, seconds: 0.4, duration: 1, language: language,
                           created: "2026-10-13T09:41:00.000Z", cleanup: nil, termFix: nil, route: nil, server: nil,
                           appId: nil, appName: nil, place: nil, delivery: nil)
    }

    @Test func runs_are_saved_newest_first_and_persist() async {
        let store = folder()
        let history = TranscriptHistory(store: store)
        history.save(record("a", "First", language: "nl"))
        history.save(record("b", "Second"))
        history.save(record("c", "   "))
        #expect(history.runs.map(\.id) == ["b", "a"])
        history.setDelivery(.notPasted, forRun: "a")
        await history.flush()
        #expect(TranscriptHistory(store: store).runs.map(\.id) == ["b", "a"])
        #expect(TranscriptHistory(store: store).runs.last?.delivery == .notPasted)
        #expect(history.saveError == nil)
    }

    @Test func the_previous_language_skips_commands_and_auto() {
        let history = TranscriptHistory(store: nil)
        #expect(history.previousLanguage == nil)
        history.save(record("a", "Hallo", language: "nl"))
        history.save(record("b", "Open Mail", language: "en", mode: .routine))
        history.save(record("c", "Hm", language: "auto"))
        #expect(history.previousLanguage == "nl")
        #expect(history.dictations.map(\.id) == ["c", "a"])
    }

    @Test func the_token_field_edits_the_words() {
        let store = folder()
        let dictionary = DictionaryModel(store: store, state: DictionaryState(words: "Orbit\nVault", apps: DictionaryApps(names: ["com.apple.mail": "Mail"], words: ["vault": ["com.apple.mail"]])))
        dictionary.setTerms(["Orbit", "Vault", "Operator"])
        #expect(dictionary.terms == ["Orbit", "Vault", "Operator"])
        #expect(dictionary.apps(of: "Vault") == ["com.apple.mail"])
        #expect(dictionary.recordingWords(appId: "com.apple.mail") == ["Vault", "Orbit", "Operator"])
        #expect(dictionary.recordingWords(appId: nil) == ["Orbit", "Operator"])
        #expect(dictionary.appTerms(appId: "com.apple.mail") == ["Vault"])
        dictionary.setTerms(["Operator", "Orbit"])
        #expect(dictionary.terms == ["Orbit", "Operator"])
        #expect(dictionary.state.apps.names.isEmpty)
        #expect(DictionaryModel(store: store).terms == ["Orbit", "Operator"])
        dictionary.enabled = false
        #expect(DictionaryModel(store: store).enabled == false)
    }

    @Test func a_word_keeps_its_note_and_sounds_like_variants() throws {
        let store = folder()
        let dictionary = DictionaryModel(store: store, state: DictionaryState(words: "Conn\nVault"))
        dictionary.setDetail(of: "conn", DictionaryDetail(note: "  our agent  environment ", soundsLike: ["Con", " kahn ", "con", ""]))
        #expect(dictionary.detail(of: "Conn") == DictionaryDetail(note: "our agent environment", soundsLike: ["con", "kahn"]))
        #expect(DictionaryModel(store: store).detail(of: "Conn").soundsLike == ["con", "kahn"], "saved")
        #expect(dictionary.wordDetails(["Conn", "Vault"]) == ["Conn": DictionaryDetail(note: "our agent environment", soundsLike: ["con", "kahn"])])
        // A rename moves them; a removed word drops them; an empty detail is not stored.
        _ = dictionary.rename("Conn", to: "Conn2")
        #expect(dictionary.detail(of: "Conn2").note == "our agent environment")
        #expect(dictionary.state.details["conn"] == nil)
        dictionary.delete("Conn2")
        #expect(dictionary.state.details.isEmpty)
        dictionary.setDetail(of: "Vault", DictionaryDetail())
        #expect(dictionary.state.details.isEmpty)
        // The worker's field: keyed by the word as sent, Codable as note and soundsLike.
        let json = try JSONEncoder().encode(["Conn": DictionaryDetail(note: "n", soundsLike: ["con"])])
        let decoded = try JSONSerialization.jsonObject(with: json) as? [String: [String: Any]]
        #expect(decoded?["Conn"]?["note"] as? String == "n")
        #expect(decoded?["Conn"]?["soundsLike"] as? [String] == ["con"])
    }

    @Test func older_dictionary_files_load_without_details() {
        let state = DictionaryState(json: ["words": .string("Conn"), "enabled": .bool(true)])
        #expect(state.details.isEmpty)
        #expect(state.json["details"] == nil, "nothing added for a Dictionary without details")
        let stored = DictionaryState(json: ["words": .string("Conn"), "details": .object(["Conn": .object(["note": .string("n"), "soundsLike": .array([.string("con")])])])])
        #expect(stored.details["conn"] == DictionaryDetail(note: "n", soundsLike: ["con"]))
        #expect(stored.extra["details"] == nil)
    }

    @Test func the_word_limit_is_kept() {
        let dictionary = DictionaryModel(store: nil, state: DictionaryState(words: (1...300).map { "w\($0)" }.joined(separator: "\n")))
        dictionary.setTerms(dictionary.terms + ["one more"])
        #expect(dictionary.terms.count == 300)
        #expect(dictionary.note == "The dictionary holds up to 300 words.")
    }
}
