import Foundation
import Testing
@testable import OperatorCore

@Suite("Texts the pages show (ported from the Tauri app)")
struct AppTextsTests {
    @Test func shortcut_details() {
        #expect(AppTexts.shortcutDetail(.default, recording: false, error: nil) == "A single tap finishes. Return finishes and sends. Escape cancels.")
        #expect(AppTexts.shortcutDetail(.default, recording: true, error: nil).hasPrefix("Press a modifier key such as left ⌥"))
        #expect(AppTexts.shortcutDetail(.default, recording: false, error: ShortcutRefusal.pastes) == "Operator pastes with ⌘V.")
        #expect(AppTexts.shortcutDetail(.hold(.leftOption), recording: false, error: nil)
                == "Hold to speak, release to finish. Return finishes and sends. Another key while holding cancels.")
        #expect(AppTexts.shortcutDetail(.double(.fn), recording: false, error: nil).hasPrefix("If fn also opens emoji"))
    }

    @Test func microphone_hint_and_options() {
        let mics = [DictationMicrophone(uid: "built-in", name: "MacBook Pro Microphone", bluetooth: false),
                    DictationMicrophone(uid: "pods", name: "AirPods", bluetooth: true)]
        #expect(AppTexts.microphoneHint(chosen: "", microphones: mics, defaultUID: "built-in", lastInput: nil) == nil)
        #expect(AppTexts.microphoneHint(chosen: "pods", microphones: mics, defaultUID: "built-in", lastInput: nil)?.hasPrefix("Bluetooth") == true)
        #expect(AppTexts.microphoneHint(chosen: "gone", microphones: mics, defaultUID: "built-in", lastInput: nil)
                == "Not connected. Operator uses the system default until it returns.")
        #expect(AppTexts.microphoneHint(chosen: "pods", microphones: mics, defaultUID: "built-in",
                                        lastInput: DictationInputDevice(name: "MacBook Pro Microphone", bluetooth: false, fellBack: true))
                == "Your chosen microphone was unavailable, so the last recording used MacBook Pro Microphone.")
        let options = AppTexts.microphoneOptions(chosen: "gone", chosenName: "Yeti", microphones: mics, defaultUID: "built-in")
        #expect(options.map(\.title) == ["System default (MacBook Pro Microphone)", "MacBook Pro Microphone", "AirPods · Bluetooth", "Yeti · not connected"])
    }

    @Test func server_status_and_test_rows() {
        let ready = DictationServerSettings(enabled: true, address: "192.0.2.7:12330", token: "t")
        #expect(AppTexts.serverStatus(DictationServerSettings(), nil) == nil)
        #expect(AppTexts.serverStatus(DictationServerSettings(enabled: true), nil) == "Sign in to use the server.")
        #expect(AppTexts.serverStatus(ready, nil) == "Connecting…")
        #expect(AppTexts.serverStatus(ready, ServerConnectionStatus(state: "ready", name: "gpuhost", latency: 11.6)) == "Connected to gpuhost · 12 ms. Dictation runs there.")
        #expect(AppTexts.serverStatus(ready, ServerConnectionStatus(state: "unavailable", error: "timeout")) == "Not reachable (timeout). Dictation runs on this Mac.")

        let running = AppTexts.serverTestRows(nil, settings: ready, status: nil)
        #expect(running.count == 4 && running.allSatisfy { $0.tone == .working })
        let result: HelperJSON = ["address": ["ok": true, "server": "gpuhost", "version": "1.2", "roundTrip": 8.2],
                                  "token": ["ok": true, "user": "Nick"], "gpu": ["error": "GPU is busy"]]
        let rows = AppTexts.serverTestRows(ServerTestState(requestId: "t", result: result), settings: ready,
                                           status: ServerConnectionStatus(state: "ready", name: "gpuhost"))
        #expect(rows.map(\.title) == ["Address", "Token", "GPU", "Dictation now"])
        #expect(rows[0].detail == "192.0.2.7:12330 — gpuhost 1.2 · 8 ms round trip.")
        #expect(rows[1].detail == "The server accepted Nick's device token.")
        #expect(rows[2].tone == .failed && rows[2].detail == "GPU is busy.")
        #expect(rows[3].tone == .success)
        let unavailable = AppTexts.serverTestRows(ServerTestState(requestId: "t", result: ["address": ["error": "no answer"]]),
                                                  settings: ready, status: nil)
        #expect(unavailable.prefix(3).allSatisfy { $0.tone == .failed })
    }

    @Test func reviewUsesRecordedRecognitionAndFallback() {
        var run = Run(id: "1", text: "Hello there")
        #expect(AppTexts.recognitionHint(run) == "The transcript before formatting.")
        run.model = OpenAITranscriptionMode.live.model
        run.server = .object(["provider": .string("openAI")])
        #expect(AppTexts.recognitionHint(run) == "What OpenAI GPT Transcribe heard.")
        #expect(AppTexts.runDetails(run) == "2 words\nOpenAI GPT Transcribe · Live")
        run.model = OpenAITranscriptionMode.standard.model
        #expect(AppTexts.runDetails(run) == "2 words\nOpenAI GPT Transcribe · Standard")
        run.model = "cohere-transcribe"
        run.server = .object(["provider": .string("openAI"), "fallback": .string("Offline.")])
        #expect(AppTexts.recognitionHint(run) == "What Cohere heard on this Mac.")
        #expect(AppTexts.runDetails(run) == "2 words\nTranscribed on this Mac. Offline.")
        run.server = .object(["name": .string("test"), "calls": .int(1)])
        #expect(AppTexts.recognitionHint(run) == "What Cohere heard.")
        run.server = nil
        #expect(AppTexts.recognitionHint(run) == "What Cohere heard.")
    }

    @Test func transcript_language_and_details() {
        #expect(AppTexts.languageLabel("en") == nil)
        #expect(AppTexts.languageLabel("auto") == nil)
        #expect(AppTexts.languageLabel("nl") == "Dutch")
        #expect(AppTexts.languageLabel("yue") == "Cantonese")
        var run = Run(id: "1", text: "Send the report to Anna today", seconds: 0.42, duration: 3.25)
        #expect(AppTexts.runDetails(run) == "6 words · 3.2 s of speech · written in 420 ms")
        run.duration = 75
        run.seconds = 1.25
        run.model = "whisper-turbo"
        run.termFix = .array([.object(["heard": .string("ana"), "term": .string("Anna")])])
        #expect(AppTexts.runDetails(run) == "6 words · 1 min 15 s of speech · written in 1.2 s · Whisper large-v3 Turbo\nDictionary fix: Anna (heard: ana)")
    }
}
