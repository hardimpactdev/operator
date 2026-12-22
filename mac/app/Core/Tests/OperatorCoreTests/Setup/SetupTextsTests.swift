import Foundation
import Testing
@testable import OperatorCore

/// First-run setup's rows (src/Onboarding.tsx).
@Suite("Set up")
struct SetupTextsTests {
    let sizes = ModelSizes.pinned

    @Test func this_mac() {
        #expect(SetupTexts.mac(nil) == "Checking…")
        #expect(SetupTexts.mac(MacSystem(appleSilicon: false, translated: false, memoryBytes: 16 << 30)) == "Operator needs a Mac with Apple silicon (M1 or later).")
        #expect(SetupTexts.mac(MacSystem(appleSilicon: true, translated: true, memoryBytes: 16 << 30)).hasPrefix("Open Operator without Rosetta"))
        #expect(!MacSystem(appleSilicon: true, translated: true, memoryBytes: nil).supported)
        #expect(SetupTexts.mac(MacSystem(appleSilicon: true, translated: false, memoryBytes: 8 << 30))
                == "Apple silicon · 8 GB memory. This works, but other apps may slow down while Operator writes.")
        #expect(SetupTexts.mac(MacSystem(appleSilicon: true, translated: false, memoryBytes: 36 << 30)) == "Apple silicon · 36 GB memory")
        #expect(SetupTexts.mac(MacSystem(appleSilicon: true, translated: false, memoryBytes: nil)) == "Apple silicon")
    }

    @Test func sizes_come_from_the_model_list() throws {
        let list = Data(#"{"models":[{"key":"whisper-turbo","files":[{"size":1600000000},{"size":18633596}]},{"key":"cohere-transcribe","files":[{"size":2418528994}]}]}"#.utf8)
        let parsed = try #require(ModelSizes(modelList: list))
        #expect(parsed.size("whisper-turbo") == "1.6 GB")
        #expect(parsed.size("qwen35-4b") == "")
        #expect(SetupTexts.speechSize(sizes) == "2.6 GB + 1.6 GB")
        #expect(sizes.size("qwen35-4b") == "3.1 GB")
        #expect(ModelSizes(modelList: Data("[]".utf8)) == nil)
    }

    @Test func the_bundled_model_list_matches_the_pinned_sizes() throws {
        // mac/whisper/Resources/models.json, from this test file.
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../../../whisper/Resources/models.json").standardizedFileURL
        let data = try Data(contentsOf: url)
        #expect(ModelSizes(modelList: data)?.bytes.filter { ModelSizes.pinned.bytes.keys.contains($0.key) } == ModelSizes.pinned.bytes)
    }

    @Test func the_speech_model_row() {
        #expect(SetupTexts.speech(SetupModelState(loaded: true, loading: false), sizes: sizes, language: .english, voiceCommands: true)
                == "Cohere Transcribe and Whisper large-v3 Turbo are ready.")
        #expect(SetupTexts.speech(SetupModelState(loaded: false, loading: false), sizes: sizes, language: .english, voiceCommands: false)
                == "Required. Cohere Transcribe, 2.6 GB, downloaded once.")
        #expect(SetupTexts.speech(SetupModelState(loaded: true, loading: false), sizes: sizes, language: .english, voiceCommands: false)
                == "Cohere Transcribe is ready.")
        #expect(SetupTexts.speech(SetupModelState(loaded: false, loading: false), sizes: sizes)
                == "Required. Cohere Transcribe and Whisper large-v3 Turbo, 2.6 GB + 1.6 GB, downloaded once.")
        #expect(SetupTexts.speech(SetupModelState(loaded: false, loading: true, progress: 0.427), sizes: sizes)
                == "Downloading Cohere Transcribe and Whisper large-v3 Turbo (2.6 GB + 1.6 GB) · 42%. This happens once.")
        #expect(SetupTexts.speech(SetupModelState(loaded: false, loading: true, message: "Loading the speech model…"), sizes: sizes) == "Loading the speech model…")
        let failed = SetupModelState(loaded: false, loading: false, error: "This Mac is offline. Connect to the internet and retry.")
        #expect(failed.failed)
        #expect(SetupTexts.speech(failed, sizes: sizes) == "This Mac is offline. Connect to the internet and retry.")
        #expect(SetupTexts.speech(SetupModelState(loaded: true, loading: false), sizes: sizes) == "Cohere Transcribe and Whisper large-v3 Turbo are ready.")
    }

    @Test func the_cleanup_model_row() {
        #expect(SetupTexts.cleanup(on: false, state: nil, speechLoaded: true) == .off)
        #expect(SetupTexts.cleanup(.off, state: nil, sizes: sizes, enabled: false) == "Off in Settings. Dictation works without model cleanup.")
        #expect(SetupTexts.cleanup(.off, state: CleanupModelState(model: "qwen35-4b", state: .error, message: "stale"), sizes: sizes, enabled: false)
                == "Off in Settings. Dictation works without model cleanup.")
        #expect(SetupTexts.cleanup(.off, state: nil, sizes: sizes).hasPrefix("Off on this Mac: Qwen3.5 4B needs about 4 GB"))
        #expect(SetupTexts.cleanup(on: true, state: nil, speechLoaded: false) == .waiting)
        #expect(SetupTexts.cleanup(.waiting, state: nil, sizes: sizes).contains("It downloads after the speech model"))
        #expect(SetupTexts.cleanup(on: true, state: nil, speechLoaded: true) == .loading)
        #expect(SetupTexts.cleanup(on: true, state: CleanupModelState(model: "qwen35-4b", state: .loading), speechLoaded: false) == .waiting)
        let downloading = CleanupModelState(model: "qwen35-4b", state: .downloading, percent: 67.8)
        #expect(SetupTexts.cleanup(on: true, state: downloading, speechLoaded: true) == .downloading(67.8))
        #expect(SetupTexts.cleanup(.downloading(67.8), state: downloading, sizes: sizes)
                == "Downloading Qwen3.5 4B (3.1 GB) in the background · 67%. You can dictate meanwhile.")
        let failed = CleanupModelState(model: "qwen35-4b", state: .error, message: "The disk is full.")
        #expect(SetupTexts.cleanup(on: true, state: failed, speechLoaded: true) == .failed)
        #expect(SetupTexts.cleanup(.failed, state: failed, sizes: sizes) == "The disk is full.")
        #expect(SetupTexts.cleanup(.failed, state: nil, sizes: sizes) == "Qwen3.5 4B could not load.")
        #expect(SetupTexts.cleanup(on: true, state: CleanupModelState(model: "qwen35-4b", state: .ready), speechLoaded: true) == .ready)
        // Another model's state is not Qwen3.5 4B's.
        #expect(SetupTexts.cleanup(on: true, state: CleanupModelState(model: "qwen35-2b", state: .ready), speechLoaded: false) == .waiting)
    }

    @Test func permissions() {
        #expect(SetupTexts.microphone(allowed: true) == "Allowed. Operator listens only while you dictate.")
        #expect(SetupTexts.keyboard(hotkey: true, accessibility: false) == "Your shortcut works. To paste, also allow Accessibility.")
        #expect(!SetupTexts.keyboardAllowed(hotkey: true, accessibility: false))
        #expect(SetupTexts.keyboard(hotkey: false, accessibility: false).hasPrefix("Lets Operator notice your shortcut"))
    }

    @Test func dictate_once() {
        #expect(SetupTexts.practice(done: false, shortcut: .setting("double:rightOption")) == "Click in any text field. Double-tap right ⌥, say a sentence, then tap right ⌥ once more.")
        #expect(SetupTexts.practice(done: false, shortcut: .setting("hold:fn")) == "Click in any text field. Hold fn, say a sentence, then release it.")
        #expect(SetupTexts.practice(done: false, shortcut: .setting("off")) == "Click in any text field. Double-tap right ⌥, say a sentence, then tap right ⌥ once more.")
        #expect(SetupTexts.practice(done: true, shortcut: .setting("off")) == "Done. Your text is in the list of transcriptions.")
        let since = Date(timeIntervalSince1970: 1_760_000_000)
        let before = Run(id: "a", text: "x", mode: .dictation, created: "2025-10-09T08:53:19.000Z")
        let after = Run(id: "b", text: "y", mode: .dictation, created: "2025-10-09T08:53:21.000Z")
        #expect(!SetupTexts.practised([before], since: since))
        #expect(SetupTexts.practised([before, after], since: since))
    }

    @Test func start_using_operator_needs_this_mac_the_permissions_and_the_speech_model() {
        let mac = MacSystem(appleSilicon: true, translated: false, memoryBytes: 16 << 30)
        #expect(SetupTexts.ready(system: mac, microphone: true, hotkey: true, speechLoaded: true))
        #expect(!SetupTexts.ready(system: mac, microphone: true, hotkey: true, speechLoaded: false))
        #expect(!SetupTexts.ready(system: mac, microphone: false, hotkey: true, speechLoaded: true))
        #expect(!SetupTexts.ready(system: MacSystem(appleSilicon: true, translated: true, memoryBytes: nil), microphone: true, hotkey: true, speechLoaded: true))
    }
}
