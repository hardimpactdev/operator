import Foundation
import Testing
@testable import OperatorCore

/// Dictionary → Learn from corrections: the setting, the paste's flag, and the way of an
/// `observedCorrection` to its run.
@MainActor
struct LearnFromCorrectionsTests {
    private let notes = AppRef(id: "com.apple.Notes", name: "Notes")

    private func harness(learn: Bool = true, dictionary: Bool = true) -> Harness {
        var settings = DictationSettings()
        settings.learnFromCorrections = learn
        settings.dictionaryEnabled = dictionary
        let h = Harness(settings: settings)
        h.loaded()
        return h
    }

    /// One dictation up to its paste; returns its ID.
    @discardableResult
    private func paste(_ h: Harness, _ text: String = "Ask Quen now.") -> String {
        h.control("start", paste: true); h.emit("recording"); h.control("stop"); h.audio()
        let id = h.transcribeID
        h.result(id, text)
        h.emit("pasted", ["requestId": .string(id)])
        return id
    }

    private func correct(_ h: Harness, _ id: String?, _ fields: [String: HelperJSON] = [:]) async {
        var event: [String: HelperJSON] = ["pasted": "Quen", "edited": "Qwen", "appId": .string(notes.id), "appName": .string(notes.name)]
        if let id { event["requestId"] = .string(id) }
        h.emit("observedCorrection", event.merging(fields) { $1 })
        await h.settle()
    }

    @Test func the_setting_is_off_until_chosen_and_persists() throws {
        for json in ["{}", #"{"screenContext":true,"cohereMetal":true}"#, #"{"learnFromCorrections":"yes"}"#] {
            #expect(try !JSONDecoder().decode(Settings.self, from: Data(json.utf8)).learnFromCorrections)
        }
        for enabled in [true, false] {
            var settings = Settings()
            settings.learnFromCorrections = enabled
            let saved = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
            #expect(saved == settings && saved.learnFromCorrections == enabled && saved.extra.isEmpty)
            #expect(DictationSettings(saved, dictionaryEnabled: true, memoryBytes: 32 << 30).watchesCorrections == enabled)
            #expect(!DictationSettings(saved, dictionaryEnabled: false, memoryBytes: 32 << 30).watchesCorrections)
        }
    }

    @Test func the_protocol_carries_the_watch() throws {
        let paste = NativeRequest.paste(.init(text: "Hi", requestId: "r", watchCorrections: true))
        let line = try HelperLine.encode(paste)
        #expect(line == #"{"action":"paste","requestId":"r","text":"Hi","watchCorrections":true}"#)
        #expect(try JSONDecoder().decode(NativeRequest.self, from: Data(line.utf8)) == paste)
        let cancel = try HelperLine.encode(NativeRequest.cancelCorrectionWatch)
        #expect(cancel == #"{"action":"cancelCorrectionWatch"}"#)
        #expect(try JSONDecoder().decode(NativeRequest.self, from: Data(cancel.utf8)) == .cancelCorrectionWatch)
        #expect(HelperEvent("observedCorrection").kind == .observedCorrection)
    }

    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func a_paste_is_watched_only_with_both_switches_on(learn: Bool, dictionary: Bool) async {
        let h = harness(learn: learn, dictionary: dictionary)
        let id = paste(h)
        #expect(h.commands("paste").last?["watchCorrections"]?.bool == (learn && dictionary ? true : nil))
        await correct(h, id)
        #expect(h.runs.observed.count == (learn && dictionary ? 1 : 0))
    }

    @Test func a_correction_reaches_its_run_once() async {
        let h = harness()
        let id = paste(h)
        #expect(h.runs.runs.first?.id == id)
        await correct(h, id)
        await correct(h, id)
        #expect(h.runs.observed.count == 1)
        let edit = h.runs.observed.first
        #expect(edit?.run == id && edit?.pasted == "Quen" && edit?.edited == "Qwen" && edit?.app == notes)
        #expect(h.c.status == .ready && h.c.error.isEmpty)
    }

    @Test func unknown_and_incomplete_corrections_are_dropped() async {
        let h = harness()
        await correct(h, "r1")
        let first = paste(h)
        let second = paste(h)
        for id in [nil, "missing", first] { await correct(h, id) }
        await correct(h, second, ["edited": ""])
        await correct(h, second, ["pasted": .null])
        #expect(h.runs.observed.isEmpty)
        await correct(h, second, ["appId": ""])
        #expect(h.runs.observed.map(\.run) == [second] && h.runs.observed.first?.app == nil)
    }

    @Test func turning_either_switch_off_cancels_the_watch() async {
        for turnOff in [{ $0.learnFromCorrections = false }, { $0.dictionaryEnabled = false }] as [(inout DictationSettings) -> Void] {
            let h = harness()
            let id = paste(h)
            #expect(h.commands("cancelCorrectionWatch").isEmpty)
            turnOff(&h.c.settings)
            #expect(h.commands("cancelCorrectionWatch").count == 1 && h.channel.engines("cancelCorrectionWatch") == [.native])
            await correct(h, id)
            // Turned on again: the cancelled paste stays forgotten.
            h.c.settings.learnFromCorrections = true
            h.c.settings.dictionaryEnabled = true
            await correct(h, id)
            #expect(h.runs.observed.isEmpty && h.commands("cancelCorrectionWatch").count == 1)
        }
        // Nothing to cancel while it was off, and a helper that cannot be reached disturbs nothing.
        let off = harness(learn: false)
        off.c.settings.dictionaryEnabled = false
        #expect(off.commands("cancelCorrectionWatch").isEmpty)
        let h = harness()
        h.control("start"); h.emit("recording")
        h.channel.failing = ["cancelCorrectionWatch"]
        h.c.settings.learnFromCorrections = false
        #expect(h.c.status == .recording && h.c.error.isEmpty)
    }

    @Test func the_archive_keeps_the_edit_and_refuses_a_deleted_run() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [])
        let archive = try #require(history.archive)
        var settings = DictationSettings()
        settings.learnFromCorrections = true
        var ids = 0
        let channel = FakeChannel()
        let coordinator = DictationCoordinator(channel: channel, clock: ManualClock(), keys: FakeKeys(), runs: history, words: StaticWordSource(),
                                               settings: settings, makeID: { ids += 1; return "run\(ids)" })
        func send(_ type: String, _ fields: [String: HelperJSON] = [:], _ engine: HelperEngine = .native) {
            coordinator.handle(HelperEvent(type, engine: engine, fields))
        }
        coordinator.launch()
        send("loaded", ["model": "cohere-transcribe", "detector": "none", "voiceCommands": .bool(settings.voiceCommands)], .speech)
        func dictate() -> String {
            _ = coordinator.control(.start, paste: true)
            send("recording"); _ = coordinator.control(.stop)
            send("audio", ["samples": 16000, "recorded": true])
            let id = channel.commands("transcribe").last?["requestId"]?.string ?? ""
            send("result", ["requestId": .string(id), "model": "cohere-transcribe", "text": "Ask Quen now."], .speech)
            send("pasted", ["requestId": .string(id)])
            return id
        }
        func correct(_ id: String) {
            send("observedCorrection", ["requestId": .string(id), "pasted": "Quen", "edited": "Qwen", "appId": "com.apple.Notes", "appName": "Notes"])
        }

        let kept = dictate()
        let revision = history.suggestionRevision
        correct(kept)
        for _ in 0..<500 where history.suggestionRevision == revision { try await Task.sleep(for: .milliseconds(10)) }
        let edits = try archive.observedEdits(kept)
        #expect(edits.map(\.pasted) == ["Quen"] && edits.map(\.edited) == ["Qwen"] && edits.first?.app == notes)
        // Not a review label.
        #expect(try archive.detail(kept)?.corrections.isEmpty == true && archive.detail(kept)?.faults.isEmpty == true)

        let deleted = dictate()
        try await history.delete(deleted)
        let before = history.suggestionRevision
        correct(deleted)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try archive.observedEdits(deleted).isEmpty)
        #expect(history.suggestionRevision == before && history.saveError == nil)
    }
}
