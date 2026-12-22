import Foundation
import Observation
import Synchronization
import Testing
@testable import OperatorCore

/// Pause transcription, Stream text, layout, commands, Return, models that stay loaded and the paste
/// handshake. Names in quotes are scripts/warmup.test.tsx's.
@MainActor
@Suite("Dictation: pauses, commands, models stay loaded, paste handshake")
struct DictationLiveTests {
    @Test("Stream text is off until turned on, then a pause shows the words and still waits to paste")
    func streamText() {
        let h = Harness()
        #expect(!h.c.settings.streamText)
        #expect(h.c.liveText == "")
        let id = h.pauseRecording()
        h.pause(id)
        #expect(h.commands("preparePause")[0]["stream"] == nil)
        h.c.settings.streamText = true
        h.emit("pauseReady", ["requestId": .string(id), "preparedSeconds": 5.65, "segments": 1], .speech)
        h.pause(id)
        #expect(h.commands("preparePause").last?["stream"]?.bool == true)
        h.emit("streamText", ["requestId": .string(id), "text": "Hello from the pause"], .speech)
        #expect(h.c.liveText == "Hello from the pause")
        #expect(h.c.status == .recording)
        #expect(h.commands("paste").isEmpty)
        h.emit("streamText", ["requestId": "other", "text": "Not this dictation"], .speech)
        #expect(h.c.liveText == "Hello from the pause")
        h.gesture(.escape)
        h.gesture(.double); h.emit("recording")
        let pasted = h.recordID
        #expect(h.c.liveText == "")
        h.emit("audioPause", ["requestId": .string(pasted), "endSeconds": 6, "cutSample": 90400])
        #expect(h.commands("preparePause").last?["stream"]?.bool == true)
        h.emit("streamText", ["requestId": .string(pasted), "text": "Live phrase"], .speech)
        #expect(h.c.liveText == "Live phrase")
        #expect(h.commands("paste").isEmpty)
        h.gesture(.single); h.audio(["requestId": .string(pasted)])
        h.result(pasted, "Live phrase and the rest")
        #expect(h.commands("paste").count == 1)
        #expect(h.commands("paste")[0]["text"]?.string == "Live phrase and the rest")
    }

    @Test("pause work is bounded and cannot finish, save or paste during capture")
    func pauseWorkIsBounded() {
        let h = Harness()
        let id = h.pauseRecording()
        #expect(h.commands("record").last?["pauseTranscription"]?.bool == true)
        h.pause(id); h.pause(id)
        #expect(h.commands("preparePause").count == 1)
        // The native Silero cut reaches the worker unchanged.
        let first = h.commands("preparePause")[0]
        #expect(first["requestId"]?.string == id && first["endSeconds"]?.double == 6 && first["cutSample"]?.int == 90400)
        // The hint that arrived meanwhile is sent once the first is ready (one in flight).
        h.emit("pauseReady", ["requestId": .string(id), "preparedSeconds": 5.65, "segments": 1], .speech)
        #expect(h.commands("preparePause").count == 2)
        #expect(h.c.status == .recording && h.runs.runs.isEmpty)
        #expect(h.c.pausePreparedSeconds == 5.65)
        #expect(h.commands("paste").isEmpty)
        #expect(h.commands("preparePause")[1]["sentenceCut"] == nil)
        // Only the newest waits, and a sentence gap never replaces a waiting Silero pause.
        h.emit("audioPause", ["requestId": .string(id), "endSeconds": 7, "cutSample": 100000])
        h.emit("audioPause", ["requestId": .string(id), "endSeconds": 7.5, "cutSample": 110000, "sentenceCut": true])
        h.emit("pauseReady", ["requestId": .string(id), "preparedSeconds": 5.65, "segments": 1], .speech)
        #expect(h.commands("preparePause").count == 3)
        #expect(h.commands("preparePause")[2]["cutSample"]?.int == 100000)
        #expect(h.commands("preparePause")[2]["sentenceCut"] == nil)
        // A sentence cut (operator-native's SentenceRule) is marked for the worker.
        h.emit("pauseReady", ["requestId": .string(id), "preparedSeconds": 5.65, "segments": 1], .speech)
        h.emit("audioPause", ["requestId": .string(id), "endSeconds": 9.2, "cutSample": 145600, "sentenceCut": true])
        let cut = h.commands("preparePause")[3]
        #expect(cut["cutSample"]?.int == 145600 && cut["sentenceCut"]?.bool == true)
        h.control("stopAndWait", id: "pause-completion"); h.audio(["speechEnd": 81920])
        #expect(h.commands("transcribe").last?["pauseTranscription"]?.bool == true)
        #expect(h.commands("transcribe").last?["speechEnd"]?.int == 81920)
        #expect(h.reply("pause-completion") == nil)
        h.result(id, "Full text")
        #expect(h.commands("paste").count == 1)
        h.emit("pasted", ["requestId": .string(id)])
        #expect(h.reply("pause-completion") == 200)
    }

    @Test("failed pause stays recording and final still transcribes")
    func failedPause() {
        let h = Harness()
        let id = h.pauseRecording(); h.pause(id)
        h.emit("pauseReady", ["requestId": .string(id), "message": "Snapshot unavailable"], .speech)
        #expect(h.c.status == .recording); #expect(h.commands("cancel").isEmpty)
        h.pause(id); #expect(h.commands("preparePause").count == 1)
        h.control("stop"); h.audio(); #expect(h.commands("transcribe").count == 1)
    }

    @Test("a pause request that cannot be sent never ends the recording")
    func pauseSendFailure() {
        let h = Harness()
        h.channel.failing = ["preparePause"]
        let id = h.pauseRecording(); h.pause(id)
        #expect(h.c.status == .recording && h.c.error == "")
        h.channel.failing = []
        h.pause(id)
        #expect(h.commands("preparePause").count == 1)
        h.control("stop"); h.audio()
        #expect(h.commands("transcribe").count == 1)
    }

    @Test("cancel then new recording rejects stale pause and native audio events")
    func staleEventsAfterCancel() {
        let h = Harness()
        let old = h.pauseRecording(); h.pause(old)
        h.gesture(.escape)
        #expect(h.commands("discardPauses").count == 1)
        h.control("start"); h.emit("recording")
        let id = h.recordID
        h.emit("pauseReady", ["requestId": .string(old), "preparedSeconds": 5], .speech)
        h.emit("audio", ["requestId": .string(old), "samples": 16000, "recorded": true])
        h.emit("cancelled", ["requestId": .string(old)]); h.pause(old); h.pause(id)
        #expect(h.commands("transcribe").isEmpty)
        #expect(h.commands("preparePause").count == 2)
        #expect(h.c.status == .recording)
        // Late audio of the old recording is freed.
        #expect(h.releases() == [old])
    }

    @Test("pauses respect off, command mode, cold model and stop")
    func pausesRespectModes() {
        let h = Harness(router: true)
        h.c.settings.pauseTranscription = false
        h.loaded(); h.control("start"); h.emit("recording")
        h.pause(h.recordID)
        #expect(h.commands("preparePause").isEmpty)
        h.gesture(.escape)
        h.c.settings.pauseTranscription = true
        h.gesture(.command); h.emit("recording")
        #expect(h.commands("record").last?["pauseTranscription"]?.bool == false)
        h.pause(h.recordID)
        #expect(h.commands("preparePause").isEmpty)
        h.gesture(.escape)
        h.c.loaded = nil
        h.control("start"); h.emit("recording")
        let id = h.recordID
        h.pause(id); #expect(h.commands("preparePause").isEmpty)
        h.loaded(); h.control("stop"); h.pause(id)
        #expect(h.commands("preparePause").isEmpty)
    }

    @Test("late microphone start after cancellation is stopped without reviving the session")
    func lateMicrophoneStart() {
        let h = Harness()
        let id = h.pauseRecording()
        h.gesture(.escape)
        h.emit("recording", ["requestId": .string(id)])
        #expect(h.commands("cancel").count == 2)
        #expect(h.c.status == .ready)
        h.pause(id); #expect(h.commands("preparePause").isEmpty)
    }

    @Test("post-processing prefills the reference during the recording; commands, None and cancels are handled")
    func prefillsReference() {
        let h = Harness(router: true)
        let prepares = { h.commands("prepareCleanup") }
        h.words.global = ["Qwen", "Tauri"]
        h.c.settings.postProcessing = "none"
        h.loaded()
        // None: nothing to prepare.
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        #expect(prepares().isEmpty)
        h.result(h.transcribeID, "Plain")
        h.c.settings.postProcessing = "qwen35-4b"
        h.control("start"); h.emit("recording")
        let id = h.recordID
        #expect(prepares() == [["action": "prepareCleanup", "requestId": .string(id), "postProcessing": "qwen35-4b", "language": "auto",
                                "dictionary": ["Qwen", "Tauri"], "context": ""]])
        // The screen context arrives during the recording: prepared again with it; a stale one is ignored.
        h.emit("screenContextReady", ["requestId": "old", "context": "Other"])
        h.emit("screenContextReady", ["requestId": .string(id), "context": "Orbit Forksmith", "contextSource": "Screenshot OCR"])
        #expect(prepares().count == 2)
        #expect(prepares()[1]["context"]?.string == "Orbit Forksmith" && prepares()[1]["dictionary"] == ["Qwen", "Tauri"])
        // Escape: the worker drops the prepared line.
        h.gesture(.escape)
        #expect(h.commands("discardPauses").last?["requestId"]?.string == id)
        // Commands never use post-processing.
        h.gesture(.command); h.emit("recording")
        #expect(prepares().count == 2)
        h.gesture(.escape)
        // Context after the stop changes nothing.
        h.control("start"); h.emit("recording"); h.control("stop")
        let last = h.recordID
        h.emit("screenContextReady", ["requestId": .string(last), "context": "Late"])
        #expect(prepares().compactMap { $0["requestId"]?.string } == [id, id, last])
    }

    /// A request without the fields that only the stop carries.
    private func settings(_ request: HelperJSON) -> [String: HelperJSON] {
        var fields = request.object ?? [:]
        for key in ["action", "samples", "speechEnd", "contextSource"] { fields[key] = nil }
        return fields
    }

    @Test("tail preparation: the worker gets the stop's request while recording, and again only when it changes")
    func tailPreparation() {
        let h = Harness()
        let tails = { h.commands("prepareTail") }
        h.words.global = ["Qwen"]
        h.words.byApp = ["com.apple.mail": ["Orbit"]]
        let context: HelperJSON = ["appId": "com.apple.mail", "appName": "Mail", "appCategory": "public.app-category.productivity", "pageTitle": "Re: launch"]
        h.loaded(); h.control("start")
        #expect(tails().isEmpty, "nothing before the recording runs")
        h.emit("recording", ["navigationContext": context])
        let id = h.recordID
        #expect(tails().count == 1)
        #expect(tails()[0]["requestId"]?.string == id && tails()[0]["samples"]?.int == 0 && tails()[0]["context"]?.string == "")
        #expect(tails()[0]["pauseTranscription"]?.bool == true && tails()[0]["speechEnd"] == nil)
        // After the speech route and the cleanup prefix, so a tail pass finds both.
        let order = h.channel.sent.compactMap { $0.command["action"]?.string }.filter { ["prepareSpeech", "prepareCleanup", "prepareTail"].contains($0) }
        #expect(order == ["prepareSpeech", "prepareCleanup", "prepareTail"])
        // The screen context arrives: the stop will carry it, so the worker prepares for that request.
        h.emit("screenContextReady", ["requestId": "old", "context": "Other"])
        #expect(tails().count == 1, "another recording's context is ignored")
        h.emit("screenContextReady", ["requestId": .string(id), "context": "Orbit Forksmith", "contextSource": "Screenshot OCR"])
        #expect(tails().count == 2 && tails()[1]["context"]?.string == "Orbit Forksmith")
        h.emit("screenContextReady", ["requestId": .string(id), "context": "Orbit Forksmith", "contextSource": "Screenshot OCR"])
        #expect(tails().count == 2, "the same request is not sent again")
        // The stop: exactly the prepared settings, plus the audio.
        h.control("stop"); h.audio(["context": "Orbit Forksmith", "contextSource": "Screenshot OCR", "speechEnd": 12000])
        let stop = h.commands("transcribe")[0]
        #expect(settings(stop) == settings(tails()[1]))
        #expect(stop["samples"]?.int == 16000 && stop["speechEnd"]?.int == 12000)
        #expect(stop["dictionary"] == ["Orbit", "Qwen"] && stop["appTerms"] == ["Orbit"] && stop["layout"]?.bool == true
            && stop["postProcessing"]?.string == "qwen35-4b" && stop["language"]?.string == "auto")
        h.emit("screenContextReady", ["requestId": .string(id), "context": "Late"])
        #expect(tails().count == 2, "nothing after the stop")
        h.result(h.transcribeID, "Hi")
    }

    @Test("tail preparation: a stop with other settings than prepared differs from the prepared request")
    func tailPreparationSettingsChange() {
        let h = Harness()
        h.words.global = ["Qwen"]
        h.loaded(); h.control("start"); h.emit("recording")
        let prepared = h.commands("prepareTail")[0]
        // The screen context at the stop is not the one prepared with (it never became ready): the
        // worker sees another request and drops what it prepared.
        h.control("stop"); h.audio(["context": "Other window"])
        #expect(settings(h.commands("transcribe")[0]) != settings(prepared))
        #expect(h.commands("transcribe")[0]["context"]?.string == "Other window")
        h.result(h.transcribeID, "Hi")
        // Each recording is prepared with its own snapshot: a Dictionary or cleanup change applies to the next one.
        h.words.global = ["Qwen", "Tauri"]
        h.c.settings.postProcessing = "none"
        h.control("start"); h.emit("recording")
        let next = h.commands("prepareTail")[1]
        #expect(next["dictionary"] == ["Qwen", "Tauri"] && next["postProcessing"] == nil && next["requestId"]?.string == h.recordID)
        h.control("stop"); h.audio()
        #expect(settings(h.commands("transcribe")[1]) == settings(next))
    }

    @Test("tail preparation: only local dictations with live transcription; cancels drop it; a late or restarted worker gets it")
    func tailPreparationScope() {
        let h = Harness()
        let tails = { h.commands("prepareTail") }
        // Commands are never prepared.
        h.loaded()
        h.gesture(.command); h.emit("recording")
        #expect(tails().isEmpty)
        h.gesture(.escape)
        // Without "Transcribe during pauses" the stop does not use the live window: nothing to prepare.
        h.c.settings.pauseTranscription = false
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        #expect(tails().isEmpty)
        h.result(h.transcribeID, "Plain")
        h.c.settings.pauseTranscription = true
        // Escape: the worker drops everything prepared for the recording.
        h.control("start"); h.emit("recording")
        let cancelled = h.recordID
        #expect(tails().map { $0["requestId"]?.string } == [cancelled])
        h.gesture(.escape)
        #expect(h.commands("discardPauses").last?["requestId"]?.string == cancelled)
        h.emit("screenContextReady", ["requestId": .string(cancelled), "context": "Late"])
        #expect(tails().count == 1, "nothing for a cancelled recording")
        // A worker that loads during the recording (a restart) is told again, with the newest context.
        h.control("start"); h.emit("recording")
        let id = h.recordID
        h.emit("screenContextReady", ["requestId": .string(id), "context": "Orbit"])
        #expect(tails().count == 3)
        let routes = h.commands("prepareSpeech").count
        h.loaded()
        #expect(tails().count == 4 && tails()[3] == tails()[2])
        // The new worker has no language route either: it gets that first, for the same recording.
        #expect(h.commands("prepareSpeech").count == routes + 1 && h.commands("prepareSpeech").last?["requestId"]?.string == id)
        let sent = h.channel.sent.compactMap { $0.command["action"]?.string }.filter { ["prepareSpeech", "prepareTail"].contains($0) }
        #expect(Array(sent.suffix(2)) == ["prepareSpeech", "prepareTail"])
        // A send that fails is tried again with the next change, and never ends the recording.
        h.channel.failing = ["prepareTail"]
        h.emit("screenContextReady", ["requestId": .string(id), "context": "Orbit two"])
        h.channel.failing = []
        #expect(h.c.status == .recording)
        h.emit("screenContextReady", ["requestId": .string(id), "context": "Orbit two"])
        #expect(tails().last?["context"]?.string == "Orbit two" && tails().count == 6)
    }

    @Test("tail preparation: a recording that starts before the model has loaded is prepared once it has")
    func tailPreparationWaitsForModel() {
        let h = Harness()
        h.control("start"); h.emit("recording")
        #expect(h.commands("prepareTail").isEmpty)
        h.loaded()
        #expect(h.commands("prepareTail").map { $0["requestId"]?.string } == [h.recordID])
        #expect(h.commands("prepareSpeech").last?["requestId"]?.string == h.recordID)
    }

    @Test("a worker that loads while nothing records, or during a command, gets no route or tail request")
    func workerLoadOutsideDictation() {
        let h = Harness()
        h.loaded()
        #expect(h.commands("prepareSpeech").isEmpty && h.commands("prepareTail").isEmpty)
        // After the stop the recording is being transcribed: nothing to prepare any more.
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        let routes = h.commands("prepareSpeech").count, tails = h.commands("prepareTail").count
        h.loaded()
        #expect(h.commands("prepareSpeech").count == routes && h.commands("prepareTail").count == tails)
        h.result(h.transcribeID, "Hi")
        // A command recording: its route is restored, and it is never prepared.
        h.gesture(.command); h.emit("recording")
        h.loaded()
        #expect(h.commands("prepareTail").count == tails)
        #expect(h.commands("prepareSpeech").last?["requestId"]?.string == h.recordID)
    }

    @Test("the recording's app picks its Dictionary words and gets the layout pass and decision app")
    func appWordsLayoutAndDecisionApp() {
        let h = Harness()
        h.words.global = ["Qwen"]
        h.words.byApp = ["com.apple.mail": ["Orbit"], "com.apple.Safari": ["Laravel"]]
        h.loaded(); h.control("start")
        let context: HelperJSON = ["appId": "com.apple.mail", "appName": "Mail", "appCategory": "public.app-category.productivity", "pageTitle": "Re: launch"]
        h.emit("recording", ["navigationContext": context])
        h.pause(h.recordID)
        let pause = h.commands("preparePause")[0]
        #expect(pause["dictionary"] == ["Orbit", "Qwen"])
        #expect(pause["layout"]?.bool == true)
        #expect(pause["app"] == ["name": "Mail", "id": "com.apple.mail", "category": "public.app-category.productivity", "title": "Re: launch"])
        #expect(pause["appTerms"] == ["Orbit"])
        h.control("stop"); h.audio()
        let job = h.commands("transcribe")[0]
        #expect(job["layout"]?.bool == true && job["appTerms"] == ["Orbit"])
        h.result(h.transcribeID, "Hi")
        #expect(h.runs.runs[0].appId == "com.apple.mail" && h.runs.runs[0].appName == "Mail" && h.runs.runs[0].place == nil)
        // Layout off without Sentence rewrite; never into Operator itself.
        h.c.settings.rewrite = false
        h.control("start"); h.emit("recording", ["navigationContext": context]); h.control("stop"); h.audio()
        #expect(h.commands("transcribe")[1]["layout"] == nil)
        h.c.settings.rewrite = true
        h.control("start"); h.emit("recording", ["navigationContext": ["appId": "com.nckrtl.operator", "appName": "Operator"]]); h.control("stop"); h.audio()
        #expect(h.commands("transcribe")[2]["app"] == nil && h.commands("transcribe")[2]["layout"] == nil)
    }

    @Test("changing Sentence rewrite reloads the cleanup model; None unloads it")
    func rewriteAndNone() {
        let h = Harness()
        h.loaded()
        h.c.settings.rewrite = false
        #expect(h.commands("loadCleanup").last == ["action": "loadCleanup", "model": "qwen35-4b", "decisionContext": true, "rewrite": false])
        h.c.settings.postProcessing = "none"
        #expect(h.commands("unloadCleanup").count == 1)
        #expect(h.c.cleanupState == nil)
        #expect(h.status.statuses.last?.postProcessingState == "off")
    }

    @Test("English and cleanup Off reach start, live pauses, final requests and status with the server on")
    func englishWithoutCleanup() {
        var saved = Settings()
        saved.cleanupEngine = .qwen
        saved.cleanupEnabled = false
        saved.language = .english
        saved.voiceCommands = false
        saved.layout = .everywhere
        saved.server.enabled = true
        saved.server.address = "localhost:12330"
        saved.server.token = "test"
        let settings = DictationSettings(saved, dictionaryEnabled: true, memoryBytes: 32 << 30)
        let h = Harness(settings: settings)
        h.emit("online", [:], .speech)
        #expect(h.commands("loadCleanup").isEmpty)
        #expect(h.commands("load").last?["detector"]?.string == "none")
        #expect(h.commands("load").last?["voiceCommands"]?.bool == false)
        let id = h.pauseRecording()
        #expect(h.c.isBusy)
        #expect(h.commands("prepareSpeech").last?["language"]?.string == "en")
        #expect(h.commands("prepareCleanup").isEmpty)
        h.pause(id)
        h.control("stop"); h.audio()
        #expect(h.c.isBusy)
        for action in ["preparePause", "transcribe"] {
            let request = h.commands(action).last
            #expect(request?["language"]?.string == "en")
            #expect(request?["cleanupEnabled"]?.bool == false)
            #expect(request?["postProcessing"] == nil)
            #expect(request?["layout"] == nil)
            #expect(request?["alternatives"] == nil)
            #expect(request?["termFix"] == nil)
        }
        let status = StatusSnapshot(h.c.statusSnapshot)
        #expect(status.language == "en" && status.languageDetector == "none")
        #expect(!status.termFix)
        #expect(status.postProcessing.model == "none" && status.postProcessing.state == "off")
        h.result(id, "Um, this fucking disk holds 3 terabytes.", ["language": "en", "route": ["model": "cohere-transcribe", "language": "en", "source": "fixed"]])
        #expect(h.runs.runs.last?.language == "en")
        #expect(h.runs.runs.last?.text == "Um, this fucking disk holds 3 terabytes.")
        #expect(h.c.lastRoute?["source"]?.string == "fixed")
        saved.cleanupEnabled = true
        saved.language = .auto
        h.c.settings = DictationSettings(saved, dictionaryEnabled: true, memoryBytes: 32 << 30)
        #expect(h.commands("loadCleanup").last?["model"]?.string == "qwen35-4b")
        #expect(h.c.statusSnapshot.languageDetector == "none")
        #expect(h.commands("load").last?["detector"]?.string == "none")
        h.loaded()
        h.c.settings.postProcessing = "none"
        #expect(h.commands("unloadCleanup").count == 1)
        h.emit("cleanupError", ["model": "qwen35-4b", "message": "stale"], .speech)
        #expect(h.c.cleanupState == nil && h.c.statusSnapshot.postProcessingState == "off")
        h.emit("online", [:], .speech)
        #expect(h.commands("loadCleanup").count == 1)
        _ = h.pauseRecording()
        #expect(h.commands("prepareSpeech").last?["language"]?.string == "auto")
        #expect(h.commands("prepareCleanup").isEmpty)
    }

    @Test("switching voice commands reloads speech residency without reloading the cleanup model; switching language needs no reload")
    func switchLanguageResidency() {
        let h = Harness()
        h.emit("online", [:], .speech)
        h.loaded()
        let cleanupLoads = h.commands("loadCleanup").count
        let initialLoads = h.commands("load").count
        // Cohere Transcribe 2 detects language natively, so switching language needs no reload.
        h.c.settings.language = "en"
        #expect(h.commands("load").count == initialLoads)
        #expect(h.c.status == .ready && h.c.statusSnapshot.languageDetector == "none")
        #expect(h.commands("loadCleanup").count == cleanupLoads)
        #expect(h.commands("load").last?["voiceCommands"]?.bool == true)
        h.c.settings.voiceCommands = false
        #expect(h.commands("load").last?["detector"]?.string == "none")
        #expect(h.commands("load").last?["voiceCommands"]?.bool == false)
        #expect(h.c.status == .loading && h.c.loaded == nil)
        h.loaded()
        h.c.settings.voiceCommands = true
        #expect(h.commands("load").last?["voiceCommands"]?.bool == true)
        #expect(h.c.status == .loading)
        h.loaded()
        h.c.settings.language = "auto"
        #expect(h.c.status == .ready && h.c.statusSnapshot.languageDetector == "none")
        #expect(h.commands("loadCleanup").count == cleanupLoads)
    }

    @Test("calibration cannot bypass the disabled Voice commands residency policy")
    func calibrationRequiresCommands() async {
        var settings = DictationSettings()
        settings.language = "en"
        settings.voiceCommands = false
        let h = Harness(settings: settings)
        let startupLoads = h.commands("load").count
        do {
            _ = try await h.c.recordCalibration(keepPrint: "test")
            Issue.record("Calibration must refuse while Voice commands is off")
        } catch {
            #expect(error.localizedDescription == "Turn on Voice commands in Settings before calibrating.")
        }
        #expect(h.commands("load").count == startupLoads && h.commands("record").isEmpty)
    }

    @Test("Qwen routes cleanup with server enabled and ignores stale events across Off")
    func cleanupSelection() throws {
        var settings = DictationSettings()
        settings.server.enabled = true
        settings.server.address = "localhost:12330"
        settings.server.token = "test"
        settings.layout = .everywhere
        let h = Harness(settings: settings)
        h.emit("online", [:], .speech)
        h.loaded()
        let oldLoad = h.c.cleanupLoadID.map(HelperJSON.string) ?? .null
        h.c.settings.postProcessing = "none"
        #expect(h.commands("unloadCleanup").count == 1)
        h.emit("cleanupLoaded", ["model": "qwen35-4b", "requestId": oldLoad], .speech)
        #expect(h.c.cleanupState == nil)
        h.c.settings.postProcessing = "qwen35-4b"
        h.emit("cleanupLoaded", ["model": "qwen35-4b", "requestId": oldLoad], .speech)
        #expect(h.c.cleanupState?.state == .loading)
        let currentLoad = try #require(h.c.cleanupLoadID)
        h.emit("cleanupError", ["model": "qwen35-4b", "message": "Model failed", "requestId": .string(currentLoad)], .speech)
        #expect(StatusSnapshot(h.c.statusSnapshot).postProcessing.message == "Model failed")
        h.emit("cleanupLoaded", ["model": "qwen35-4b", "requestId": .string(currentLoad)], .speech)
        let id = h.pauseRecording()
        h.pause(id)
        #expect(h.commands("preparePause").last?["postProcessing"]?.string == "qwen35-4b")
        h.control("stop"); h.audio()
        #expect(h.commands("transcribe").last?["postProcessing"]?.string == "qwen35-4b")
        #expect(h.commands("transcribe").last?["layout"]?.bool == true)
        h.result(id, "Recognized text")
        h.c.settings.rewrite = false
        #expect(h.commands("loadCleanup").last?["rewrite"]?.bool == false)
        #expect(h.commands("loadCleanup").last?["model"]?.string == "qwen35-4b")
    }

    @Test("Historical Apple runs remain readable after removing the provider")
    func legacyAppleHistory() throws {
        let cleanup = StoredJSON.object(["model": .string("apple-foundation"), "status": .string("kept"),
            "reasons": .array([.string("dictionaryCorrection")]), "message": .string("Historical cleanup failed")])
        let decoded = try JSONDecoder().decode(StoredJSON.self, from: JSONEncoder().encode(cleanup))
        let details = AppTexts.cleanupLines(decoded)
        #expect(details.first?.contains("Apple Foundation Models") == true)
        #expect(details.contains("dictionaryCorrection"))
        #expect(details.contains("Historical cleanup failed"))
    }

    // Commands (the CommandRouter seam; routing itself arrives with OperatorCommands)

    @Test("dictation asks for post-processing and keeps the original; commands never do")
    func postProcessingDictationOnly() async {
        let h = Harness(router: true)
        h.loaded()
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.commands("transcribe")[0]["postProcessing"]?.string == "qwen35-4b")
        h.result(h.transcribeID, "So I think it works.", ["cleanup": ["model": "qwen35-4b", "status": "cleaned", "original": "so um I think it works", "parts": ["cleaned": 1]]])
        #expect(h.runs.runs[0].text == "So I think it works.")
        #expect(h.runs.runs[0].cleanup == ["model": "qwen35-4b", "status": "cleaned", "original": "so um I think it works"])
        #expect(h.c.cleanupCounts.cleaned == 1)
        // The guard kept the transcript: no original stored, counted as kept.
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        h.result(h.transcribeID, "Got it", ["cleanup": ["model": "qwen35-4b", "status": "kept", "reasons": ["rewrite"], "seconds": 0.31, "stopSeconds": 0.05]])
        #expect(h.runs.runs[0].cleanup == ["model": "qwen35-4b", "status": "kept", "seconds": 0.31, "stopSeconds": 0.05])
        #expect(h.c.cleanupCounts.cleaned == 1 && h.c.cleanupCounts.keptOriginal == 1)
        h.gesture(.command); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.commands("transcribe")[2]["postProcessing"] == nil)
        #expect(h.commands("transcribe")[2]["matchPrints"]?.bool == true)
    }

    @Test("a timeout keeps corrected worker output and its original in history")
    func timeoutKeepsCorrections() {
        let h = Harness()
        h.loaded()
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        h.result(h.transcribeID, "Open the Mealou repo.", ["cleanup": [
            "model": "qwen35-4b", "status": "timeout", "original": "Open the Milu repo.",
        ]])
        #expect(h.runs.runs[0].text == "Open the Mealou repo.")
        #expect(h.runs.runs[0].cleanup == ["model": "qwen35-4b", "status": "timeout", "original": "Open the Milu repo."])
        #expect(h.c.cleanupCounts.timedOut == 1 && h.c.cleanupCounts.cleaned == 0)
    }

    @Test("the Dictionary term fix is always on for dictation, never for commands")
    func termFixDictationOnly() {
        let h = Harness(router: true)
        h.loaded()
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.commands("transcribe").last?["termFix"]?.bool == true)
        h.result(h.transcribeID, "Hello")
        h.gesture(.command); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.commands("transcribe").count == 2)
        #expect(h.commands("transcribe").last?["termFix"] == nil)
    }

    @Test("a command the router runs is never pasted; the overlay completes")
    func commandExecuted() async {
        let h = Harness(router: true)
        h.router.outcome = .executed(message: "Opened Safari")
        h.loaded(); h.gesture(.command); h.emit("recording")
        #expect(h.c.commandMode && h.c.statusTitle == "Listening for a command")
        h.gesture(.single); h.audio()
        h.control("stopAndWait", id: "api")
        #expect(h.reply("api") == 409)
        h.result(h.transcribeID, "Open Safari", ["prints": ["target": "app-com.apple.Safari", "distance": 0.2]])
        #expect(h.c.statusTitle == "Working on it")
        await h.settle()
        #expect(h.router.routed.first?.text == "Open Safari")
        #expect(h.router.routed.first?.prints?["distance"]?.double == 0.2)
        #expect(h.commands("paste").isEmpty)
        #expect(h.c.status == .ready && h.c.message == "Opened Safari")
        #expect(h.feedback().last == "complete")
        #expect(h.runs.runs.first?.mode == .routine)
    }

    @Test("command text the router does not run is pasted as dictation")
    func commandFallsBackToDictation() async {
        let h = Harness(router: true)
        h.loaded(); h.gesture(.command); h.emit("recording"); h.gesture(.single); h.audio()
        let id = h.transcribeID
        h.result(id, "Hello world")
        await h.settle()
        #expect(h.commands("paste").count == 1)
        // The fallback paste stays cancellable until operator-native acknowledges it.
        #expect(h.c.status == .transcribing)
        h.emit("pasted", ["requestId": .string(id)])
        #expect(h.c.status == .ready)
        #expect(h.feedback().last == "complete")
    }

    @Test("a late command result after Escape cannot execute or paste")
    func lateCommandAfterEscape() async {
        let h = Harness(router: true)
        h.router.holds = true
        h.loaded(); h.gesture(.command); h.emit("recording"); h.control("stop"); h.audio()
        h.result(h.transcribeID, "Open T3")
        await h.settle()
        h.gesture(.escape)
        #expect(h.router.cancels == 1)
        #expect(h.c.message == "Command cancelled")
        h.router.release()
        await h.settle()
        #expect(h.commands("paste").isEmpty)
        #expect(h.c.loaded == "cohere-transcribe")
        #expect(h.c.status == .ready)
    }

    @Test("Escape during pending command fallback cancels native paste and ignores late acknowledgement")
    func escapeCancelsCommandFallbackPaste() async {
        let h = Harness(router: true)
        h.loaded(); h.gesture(.command); h.emit("recording"); h.gesture(.single); h.audio()
        let id = h.transcribeID
        h.result(id, "Hello world")
        await h.settle()
        #expect(h.commands("paste").count == 1)
        h.gesture(.escape)
        #expect(h.commands("cancelPaste") == [["action": "cancelPaste", "requestId": .string(id)]])
        #expect(h.c.status == .ready)
        // The late acknowledgement changes nothing.
        h.emit("pasted", ["requestId": .string(id)])
        #expect(h.c.message == "Command cancelled")
        #expect(h.runs.runs.first?.delivery == nil)
    }

    @Test("commands and dictation both transcribe with Cohere Transcribe")
    func commandsUseCohere() {
        let h = Harness(router: true)
        h.loaded()
        h.gesture(.command); h.emit("recording"); h.gesture(.single); h.audio()
        #expect(h.commands("transcribe").last?["model"]?.string == "cohere-transcribe")
        h.gesture(.escape); h.emit("cancelled")
        h.gesture(.double); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.commands("transcribe").last?["model"]?.string == "cohere-transcribe")
        #expect(h.commands("unload").isEmpty)
        #expect(h.c.loaded == "cohere-transcribe")
    }

    @Test("API recordings never run commands; a disabled router ignores the chord")
    func apiNeverRunsCommands() {
        let h = Harness(router: true)
        h.loaded(); h.control("start"); h.emit("recording")
        #expect(!h.c.commandMode)
        h.gesture(.escape)
        h.router.isEnabled = false
        h.gesture(.command)
        #expect(h.commands("record").count == 1)
        #expect(h.c.message.contains("voice commands"))
        // Without a router (Operator today) the chord's fast-path recording is cancelled.
        let plain = Harness()
        plain.loaded(); plain.gesture(.command, requestId: "fast")
        #expect(plain.commands("cancel").last == ["action": "cancel", "requestId": "fast"])
    }

    @Test("Return finishes a dictation and asks for Return after the paste; commands and idle ignore it")
    func returnSends() async {
        let h = Harness(router: true)
        h.loaded()
        h.gesture(.submit)
        #expect(h.commands("record").isEmpty)
        h.gesture(.double); h.emit("recording")
        h.gesture(.submit)
        #expect(h.commands("stop").count == 1)
        h.audio()
        let id = h.transcribeID
        h.result(id, "Ship it")
        #expect(h.commands("paste").last == ["action": "paste", "text": "Ship it", "requestId": .string(id), "submit": true])
        // operator-native asks for Return once the paste landed: the main app presses it.
        h.emit("submitKey", ["requestId": .string(id)])
        #expect(h.keys.returns == 1)
        h.emit("pasted", ["requestId": .string(id)])
        // A plain finish pastes without Return.
        h.gesture(.double); h.emit("recording"); h.gesture(.single); h.audio()
        let plain = h.transcribeID
        h.result(plain, "Draft")
        #expect(h.commands("paste").last?["submit"] == nil)
        h.emit("pasted", ["requestId": .string(plain)])
        // A command finished with Return is just finished.
        h.gesture(.command); h.emit("recording"); h.gesture(.submit)
        #expect(h.commands("stop").count == 3)
        h.audio(); h.result(h.transcribeID, "Open Safari")
        await h.settle()
        #expect(h.commands("paste").last?["submit"] == nil)
    }

    @Test("a held shortcut interrupted by another key drops the recording")
    func holdCancel() {
        let h = Harness()
        h.loaded(); h.gesture(.holdStart, requestId: "hold-1")
        #expect(h.commands("record").isEmpty)
        #expect(h.c.status == .arming)
        h.emit("recording", ["requestId": "hold-1"])
        h.gesture(.holdCancel)
        #expect(h.commands("cancel").last?["reason"]?.string == "another key during the hold")
        #expect(h.c.status == .ready)
    }

    @Test("the fast path's recording is adopted, and cancelled when busy")
    func fastPathAdoption() {
        let h = Harness()
        h.loaded()
        h.gesture(.double, requestId: "fast-1")
        #expect(h.commands("record").isEmpty)
        #expect(!h.feedback().contains("arming"))
        h.emit("recording", ["requestId": "fast-1"])
        #expect(h.c.status == .recording)
        // A second gesture's recording while one runs: the helper ignores it; a finish cancels it by ID.
        h.gesture(.single, requestId: "fast-2")
        #expect(h.commands("cancel").last == ["action": "cancel", "requestId": "fast-2"])
        #expect(h.commands("stop").count == 1)
        h.audio(["requestId": "fast-1"])
        h.gesture(.double, requestId: "fast-3")
        #expect(h.commands("cancel").last == ["action": "cancel", "requestId": "fast-3"])
        #expect(h.transcribeID == "fast-1")
    }

    // The paste handshake (Rust main.rs): pasteKey → ⌘V → pasteResult → pasted

    @Test("pasteKey sends ⌘V from the main app, acknowledges dispatch and completes the paste")
    func pasteHandshake() {
        let h = Harness()
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stopAndWait", id: "wait"); h.audio()
        let id = h.transcribeID
        h.result(id, "Hello")
        h.emit("pasteKey", ["requestId": .string(id)])
        #expect(h.keys.pastes == 1)
        #expect(h.commands("pasteResult") == [["action": "pasteResult", "requestId": .string(id), "dispatched": true]])
        #expect(h.reply("wait") == 200)
        #expect(h.runs.runs[0].delivery == .pasted)
        #expect(h.c.status == .ready && h.c.message == "Paste shortcut sent to your active app.")
    }

    @Test("a ⌘V that cannot be sent keeps the transcript on the clipboard and fails completion")
    func pasteHandshakeFailure() {
        let h = Harness()
        h.keys.pasteFailure = "Allow Operator in Accessibility to paste."
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stopAndWait", id: "wait"); h.audio()
        let id = h.transcribeID
        h.result(id, "Hello")
        h.emit("pasteKey", ["requestId": .string(id)])
        #expect(h.commands("pasteResult").last?["dispatched"]?.bool == false)
        #expect(h.reply("wait") == 500)
        #expect(h.c.error == "Allow Operator in Accessibility to paste. Transcript copied to your clipboard.")
        #expect(h.c.status == .ready)
    }

    @Test("a skipped paste answers completion with 409 and marks the run")
    func pasteSkipped() {
        let h = Harness()
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stopAndWait", id: "wait"); h.audio()
        let id = h.transcribeID
        h.result(id, "Hello")
        h.emit("pasteSkipped", ["requestId": .string(id), "message": "Focus changed while transcribing. Transcript copied to your clipboard."])
        #expect(h.replies["wait"] == DictationControlResult(code: 409, error: "Focus changed while transcribing. Transcript copied to your clipboard.", transcribed: true, pasted: false))
        #expect(h.runs.runs[0].delivery == .notPasted)
    }

    @Test("completion times out after 119 s")
    func completionTimeout() {
        let h = Harness()
        h.control("start"); h.emit("recording"); h.control("stopAndWait", id: "slow")
        h.clock.advance(118)
        #expect(h.reply("slow") == nil)
        h.clock.advance(2)
        #expect(h.replies["slow"] == DictationControlResult(code: 504, error: "Timed out waiting for transcription and paste", pasted: false))
        // Nothing active: 409 at once.
        let idle = Harness()
        idle.control("stopAndWait", id: "none")
        #expect(idle.replies["none"]?.error == "No dictation is active")
    }

    @Test("the API's toggle, start, stop and cancel answer as React's remoteControl")
    func remoteControl() {
        let h = Harness()
        #expect(h.control("cancel") == DictationControlResult(code: 200, action: "unchanged", status: "loading"))
        #expect(h.control("toggle") == DictationControlResult(code: 202, action: "start", status: "arming"))
        #expect(h.control("start") == DictationControlResult(code: 200, action: "unchanged", status: "arming"))
        #expect(h.control("toggle")?.action == "stop")
        h.emit("recording"); h.audio()
        #expect(h.c.status == .transcribing)
        #expect(h.control("start") == DictationControlResult(code: 409, status: "transcribing", error: "Operator is busy"))
        #expect(h.control("cancel")?.code == 202)
        #expect(h.c.cancelledAt == h.clock.now)
        #expect(h.status.statuses.last?.cancelledAt == Int64(h.clock.now.timeIntervalSince1970 * 1000))
    }

    // The models stay loaded

    @Test("the models stay loaded however long Operator waits; only quitting frees them")
    func modelsStayLoaded() {
        let h = Harness()
        h.loaded()
        h.clock.advance(24 * 60 * 60)
        #expect(h.channel.restarts.isEmpty && h.commands("unload").isEmpty)
        #expect(h.c.status == .ready && h.c.loaded == "cohere-transcribe")
        #expect(h.c.statusTitle == "Ready" && h.c.statusHint == .shortcut)
    }

    // The overlay and the status card

    @Test("meter levels reach the bars without touching the observed overlay or the status")
    func levelsSkipObservation() {
        let h = Harness()
        _ = h.pauseRecording()
        h.emit("feedback", ["state": "recording"])
        var levels: [Double] = []
        h.c.onLevel = { levels.append($0.level) }
        let published = h.status.activations.count
        let invalidated = Mutex(false)
        // The menu-bar icon and the pill observe `overlay` for the phase.
        _ = withObservationTracking { h.c.overlay.phase } onChange: { invalidated.withLock { $0 = true } }
        for level in [0.2, 0.4, 0.6] { h.emit("level", ["level": .number(level)]) }
        #expect(levels == [0.2, 0.4, 0.6])
        #expect(!invalidated.withLock { $0 })
        #expect(h.c.overlay.level == 0.6 && h.c.overlay.phase == .recording)
        #expect(h.status.activations.count == published)
        h.emit("feedback", ["state": "transcribing"])
        #expect(invalidated.withLock { $0 })
    }

    @Test("a fast stop from the keyboard thread is not sent again; the state still finishes")
    func fastStopIsNotSentTwice() {
        let h = Harness()
        _ = h.pauseRecording()
        #expect(h.c.activation.stoppable && !h.c.activation.callerSession)
        h.c.gesture(.single, stopSent: true)
        #expect(h.c.status == .transcribing)
        #expect(h.commands("stop").isEmpty)
        #expect(h.c.activation.stoppable == false)
        // Without the fast stop the coordinator sends it, as before.
        let other = Harness()
        _ = other.pauseRecording()
        other.c.gesture(.single)
        #expect(other.commands("stop").count == 1)
    }

    @Test("operator-native's feedback drives the overlay; processing stays at least 250 ms")
    func overlayFeedback() {
        let h = Harness()
        let id = h.pauseRecording()
        h.emit("feedback", ["state": "arming"])
        #expect(h.c.overlay.phase == .arming && h.c.overlay.presentation == 1)
        h.emit("feedback", ["state": "recording"])
        h.emit("level", ["level": 0.5, "bands": [0.1, 2, -1]])
        #expect(h.c.overlay.level == 0.5 && h.c.overlay.bands == [0.1, 1, 0])
        h.emit("streamText", ["requestId": .string(id), "text": " Live words "], .speech)
        #expect(h.c.overlay.text == "Live words" && h.c.overlay.size.width == 420)
        h.emit("feedback", ["state": "transcribing"])
        #expect(h.c.overlay.text == "" && h.c.overlay.presentation == 1)
        h.clock.advance(0.1)
        h.emit("feedback", ["state": "complete"])
        #expect(h.c.overlay.phase == .transcribing)
        h.clock.advance(0.2)
        #expect(h.c.overlay.phase == .hidden)
        // A new recording before the deferred hide keeps showing.
        h.emit("feedback", ["state": "transcribing"])
        h.emit("feedback", ["state": "complete"])
        h.emit("feedback", ["state": "arming"])
        h.clock.advance(1)
        #expect(h.c.overlay.phase == .arming)
        // A helper that stops hides it at once.
        h.emit("exited", ["restarting": true])
        #expect(h.c.overlay.phase == .hidden)
    }

    @Test("the status card's title, hint and permissions follow the state")
    func statusCard() {
        let h = Harness()
        #expect(h.c.statusTitle == "Getting ready" && h.c.isBusy)
        h.loaded()
        #expect(h.c.statusTitle == "Ready" && h.c.statusHint == .shortcut && !h.c.isBusy)
        h.control("start")
        #expect(h.c.statusTitle == "Opening microphone" && h.c.statusHint == .escapeToCancel)
        #expect(h.status.activations.last?.armable == false)
        h.emit("recording", ["inputDevice": ["name": "AirPods", "bluetooth": true, "fellBack": false]])
        #expect(h.c.statusTitle == "Listening" && h.c.lastInputDevice == DictationInputDevice(name: "AirPods", bluetooth: true, fellBack: false))
        h.control("stop")
        #expect(h.c.statusTitle == "Writing")
        h.emit("permissions", ["microphone": true, "screenCapture": false])
        h.c.updateKeyboardPermissions(accessibility: true, hotkey: true, secureInput: false)
        #expect(h.c.permissions.microphone && h.c.permissions.hotkey && !h.c.permissions.screenCapture)
        #expect(h.status.statuses.last?.microphone == true)
        h.emit("microphones", ["devices": [["uid": "built-in", "name": "MacBook Pro Microphone", "bluetooth": false]], "defaultUid": "built-in"])
        #expect(h.c.microphones.map(\.name) == ["MacBook Pro Microphone"] && h.c.defaultMicrophone == "built-in")
        // operator-native coming online prepares the chosen microphone.
        h.c.settings.microphone = "usb"
        h.emit("online")
        #expect(h.commands("prepareMicrophone").map { $0["microphone"]?.string } == ["usb", "usb"])
        // The single-tap hint names the shortcut.
        let idle = Harness()
        idle.c.settings.shortcutStartHint = "Double-tap right ⌥"
        idle.loaded(); idle.gesture(.single)
        #expect(idle.c.message == "Double-tap right ⌥ to start.")
    }
}
