import Foundation
import Testing
@testable import OperatorCore

@MainActor @Suite("Profanity filter settings and delivery")
struct ProfanityFilterTests {
    @Test func defaultsAndPersistence() throws {
        for json in ["{}", #"{"profanityFilter":"yes"}"#] {
            let saved = try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
            #expect(!saved.profanityFilter)
        }
        var saved = Settings()
        saved.profanityFilter = true
        let restored = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(saved))
        #expect(saved == restored)
        #expect(restored.extra["profanityFilter"] == nil)
        var settings = DictationSettings(restored, dictionaryEnabled: true, memoryBytes: 32 << 30)
        #expect(settings.filtersProfanity)
        settings.rewrite = false
        #expect(!settings.filtersProfanity && settings.profanityFilter)
        settings.rewrite = true; settings.postProcessing = "none"
        #expect(!settings.filtersProfanity && settings.profanityFilter)
    }

    @Test func loadsAndSwitching() {
        let h = Harness()
        h.loaded()
        #expect(h.commands("loadCleanup").last?["profanityFilter"] == nil)
        h.c.settings.profanityFilter = true
        #expect(h.commands("loadCleanup").last?["profanityFilter"]?.bool == true)
        let on = h.c.cleanupLoadID
        #expect(on != nil)
        h.c.settings.profanityFilter = false
        #expect(h.commands("loadCleanup").last?["profanityFilter"] == nil)
        #expect(h.c.cleanupLoadID != on)
        h.emit("cleanupError", ["requestId": .string(on!), "model": "qwen35-4b", "message": "stale filter failure"], .speech)
        #expect(h.c.cleanupState?.message != "stale filter failure")
        h.c.settings.rewrite = false
        let calls = h.commands("loadCleanup").count
        h.c.settings.profanityFilter = true
        #expect(h.commands("loadCleanup").count == calls)
        h.c.settings.rewrite = true
        #expect(h.commands("loadCleanup").last?["profanityFilter"]?.bool == true)
    }

    private func harness() -> Harness {
        var settings = DictationSettings()
        settings.profanityFilter = true
        settings.server = .init(enabled: true, address: "localhost:12330", token: "test", platform: "https://test.invalid", signedIn: true)
        return Harness(settings: settings)
    }

    @Test func verifiedResultsReachPasteHistoryAndUpload() {
        let h = harness()
        h.loaded(); h.gesture(.double); h.emit("recording")
        let id = h.recordID
        h.gesture(.single); h.audio()
        h.result(id, "Ce serveur ne fonctionne pas. 3 terabytes.", ["language": "fr", "cleanup": ["model": "qwen35-4b", "status": "cleaned", "original": "Ce putain de serveur ne fonctionne pas. 3 terabytes."]])
        let expected = "Ce serveur ne fonctionne pas. 3 TB."
        #expect(h.commands("paste").last?["text"]?.string == expected)
        #expect(h.runs.runs.first?.text == expected)
        #expect(h.uploader.uploads.first?.run.text == expected)
        #expect(h.runs.runs.first?.language == "fr")
    }

    @Test func modelFailureStillDeliversMechanicallyFilteredText() {
        let h = harness()
        h.loaded(); h.gesture(.double); h.emit("recording")
        let id = h.recordID
        h.gesture(.single); h.audio()
        h.result(id, "This build is broken.", ["cleanup": ["model": "qwen35-4b", "status": "kept"]])
        #expect(h.commands("paste").last?["text"]?.string == "This build is broken.")
        #expect(h.uploader.uploads.first?.run.text == "This build is broken.")
        #expect(h.c.error.isEmpty)
    }

    @Test func allProfanityLeavesNoPaste() {
        let h = harness()
        h.loaded(); h.gesture(.double); h.emit("recording")
        let id = h.recordID
        h.gesture(.single); h.audio()
        h.result(id, "", ["cleanup": ["model": "qwen35-4b", "status": "cleaned", "original": "Fuck!"]])
        #expect(h.commands("paste").isEmpty && h.runs.runs.first?.text == "")
        #expect(h.c.message == "Nothing left after filtering.")
        #expect(h.c.error.isEmpty)
    }

    @Test func commandsAreUnaffected() async {
        var settings = DictationSettings()
        settings.profanityFilter = true
        let h = Harness(settings: settings, router: true)
        h.loaded(); h.gesture(.command); h.emit("recording")
        h.gesture(.single); h.audio(); h.result(h.transcribeID, "Open the damn window.")
        await h.settle()
        #expect(h.router.routed.first?.text == "Open the damn window.")
        #expect(h.commands("paste").last?["text"]?.string == "Open the damn window.")
    }
}
