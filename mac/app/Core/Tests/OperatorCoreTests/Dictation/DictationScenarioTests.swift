import Foundation
import Testing
@testable import OperatorCore

/// The dictation scenarios of scripts/warmup.test.tsx, ported by name. Each starts as React's
/// `beforeEach` did: the coordinator launched (ping, load), loading.
@MainActor
@Suite("Dictation scenarios (warmup.test.tsx)")
struct DictationScenarioTests {
    let h = Harness()

    init() {
        #expect(h.c.status == .loading)
    }

    @Test("cold recording starts immediately; readiness during capture does not end it")
    func coldRecording() {
        h.control("start")
        #expect(h.commands("record").count == 1)
        #expect(h.c.status == .arming)
        h.loaded()
        #expect(h.c.status == .arming)
        h.emit("recording")
        h.loaded()
        #expect(h.c.status == .recording)
        h.control("start")
        #expect(h.commands("record").count == 1)
        h.control("stop"); h.audio()
        #expect(h.commands("transcribe").count == 1)
        #expect(h.commands("load").count == 1)
    }

    @Test("short recording waits in processing, then transcribes once")
    func shortRecordingWaits() {
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.c.status == .transcribing)
        #expect(h.commands("transcribe").isEmpty)
        h.loaded(); h.loaded()
        #expect(h.c.status == .transcribing)
        #expect(h.commands("transcribe").count == 1)
    }

    @Test("stop while microphone arms still finishes the recording")
    func stopWhileArming() {
        h.control("start"); h.control("stop"); h.loaded(); h.emit("recording")
        #expect(h.commands("stop").count == 1)
        #expect(h.c.status == .transcribing)
    }

    @Test("Escape while warming cancels capture; late audio cannot transcribe")
    func escapeWhileWarming() {
        h.control("start"); h.gesture(.escape)
        h.emit("cancelled"); h.audio(); h.loaded()
        #expect(h.commands("cancel").count == 1)
        #expect(h.commands("transcribe").isEmpty)
        #expect(h.c.status == .ready)
    }

    @Test("cancel queued audio never resumes it when model readiness arrives")
    func cancelQueuedAudio() {
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        h.c.cancel(); h.loaded()
        #expect(h.commands("transcribe").isEmpty)
    }

    @Test("completion waits across warmup and only succeeds after matching paste")
    func completionWaits() {
        h.control("start"); h.emit("recording"); h.control("stopAndWait", id: "completion"); h.audio()
        #expect(h.reply("completion") == nil)
        h.loaded()
        let id = h.transcribeID
        h.emit("result", ["requestId": "wrong", "text": "ignore"], .speech)
        #expect(h.commands("paste").isEmpty)
        h.result(id, "Hello")
        #expect(h.reply("completion") == nil)
        #expect(h.commands("paste").count == 1)
        h.emit("pasted", ["requestId": .string(id)])
        #expect(h.reply("completion") == 200)
        #expect(h.replies["completion"] == DictationControlResult(code: 200, status: "complete", transcribed: true, pasted: true))
    }

    @Test("a load error during a recording keeps recording; the stop loads again and transcribes")
    func loadErrorKeepsRecording() {
        h.control("start"); h.emit("recording")
        let id = h.recordID
        h.emit("error", ["message": "Load failed"], .speech)
        #expect(h.commands("cancel").isEmpty)
        #expect(h.c.status == .recording)
        #expect(h.c.error == "Load failed")
        h.control("stop"); h.audio()
        #expect(h.commands("load").count == 2)
        h.loaded()
        #expect(h.commands("transcribe").first?["requestId"]?.string == id)
    }

    @Test("a native error during arming still ends the recording")
    func nativeErrorDuringArming() {
        h.control("start")
        h.emit("error", ["message": "No microphone is available."])
        #expect(h.commands("cancel").count == 1)
        #expect(h.c.error == "No microphone is available.")
    }

    @Test("the speech worker may stop three times during a recording; the fourth stop fails it")
    func threeSpeechRestarts() {
        h.loaded(); h.control("start"); h.emit("recording")
        for _ in 0..<3 {
            h.emit("exited", [:], .speech)
            #expect(h.commands("cancel").isEmpty)
            #expect(h.c.status == .recording)
            h.loaded()
        }
        h.emit("exited", [:], .speech)
        #expect(h.commands("cancel").count == 1)
        #expect(h.c.error.contains("kept stopping"))
        h.emit("cancelled"); h.audio()
        #expect(h.commands("transcribe").isEmpty)
        h.control("start")
        #expect(h.commands("record").count == 2)
    }

    @Test("Escape early in a dictation drops it")
    func escapeEarly() {
        h.loaded(); h.control("start"); h.emit("recording")
        h.gesture(.escape)
        #expect(h.commands("cancel").count == 1)
        #expect(h.commands("stop").isEmpty)
    }

    @Test("Escape after 20 s of dictation transcribes it into the history without pasting")
    func escapeAfterTwentySeconds() {
        h.loaded(); h.gesture(.double); h.emit("recording")
        let id = h.recordID
        h.clock.advance(21)
        h.gesture(.escape)
        #expect(h.commands("cancel").isEmpty)
        #expect(h.commands("stop").count == 1)
        #expect(h.c.status == .transcribing)
        h.audio(["requestId": .string(id)])
        h.result(id, "Five minutes of thought")
        #expect(h.runs.runs.first?.text == "5 minutes of thought")
        #expect(h.commands("paste").isEmpty)
        #expect(h.c.status == .ready)
        #expect(h.c.message.contains("history"))
    }

    @Test("repeated UI and API Cancel keep a cancelled long dictation until its result")
    func repeatedCancelKeepsHistory() {
        h.loaded(); h.gesture(.double); h.emit("recording")
        let id = h.recordID
        h.clock.advance(21)
        h.gesture(.escape)
        h.c.cancel()
        h.control("cancel")
        #expect(h.c.status == .transcribing)
        #expect(h.channel.restarts.isEmpty)
        #expect(h.commands("releaseAudio").isEmpty)
        h.audio(["requestId": .string(id)])
        h.c.cancel()
        h.result(id, "Thoughts kept after cancellation")
        #expect(h.runs.runs.first?.text == "Thoughts kept after cancellation")
        #expect(h.c.message.contains("history"))
        #expect(h.commands("paste").isEmpty)
    }

    @Test("load failure while audio waits clears it and fails completion")
    func loadFailureWhileAudioWaits() {
        h.control("start"); h.emit("recording"); h.control("stopAndWait", id: "waiting-failure"); h.audio()
        h.emit("error", ["message": "Could not prepare model"], .speech); h.loaded()
        #expect(h.commands("transcribe").isEmpty)
        #expect(h.reply("waiting-failure") == 500)
    }

    @Test("failed load dispatch cancels capture and can retry")
    func failedLoadDispatch() {
        h.c.cancel()
        h.channel.failing = ["load"]
        h.control("start")
        #expect(h.commands("cancel").count == 1)
        #expect(h.c.status == .idle)
        h.channel.failing = []
        h.control("start")
        #expect(h.commands("load").count == 3)
        #expect(h.c.status == .arming)
    }

    @Test("no-paste choice survives waiting for the model")
    func noPasteSurvivesWaiting() {
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio(); h.loaded()
        h.result(h.transcribeID, "Test")
        #expect(h.commands("paste").isEmpty)
        #expect(h.c.status == .ready)
    }

    @Test("successive warm dictations dispatch immediately without loading again")
    func successiveWarmDictations() {
        h.loaded()
        for i in 0..<3 {
            h.control("start", id: "warm-\(i)", paste: true); h.emit("recording"); h.control("stop")
            // Warm audio dispatches at once, without another loaded event.
            h.emit("audio", ["samples": 8000, "recorded": true])
            #expect(h.commands("transcribe").count == i + 1)
            #expect(h.commands("load").count == 1)
            let id = h.transcribeID
            h.result(id, "Warm result")
            #expect(h.runs.runs.first?.text == "Warm result")
            #expect(h.commands("paste").count == i + 1)
            h.emit("pasted", ["requestId": .string(id)])
            #expect(h.c.loaded == "cohere-transcribe")
        }
    }

    @Test("screen context survives model warmup and is never stored")
    func screenContextSurvivesWarmup() {
        h.control("start"); h.emit("recording"); h.control("stop")
        #expect(h.commands("record").first?["screenContext"]?.bool == false)
        h.emit("audio", ["samples": 16000, "recorded": true, "context": "Queue workers and scheduling"])
        h.loaded()
        #expect(h.commands("transcribe").first?["context"]?.string == "Queue workers and scheduling")
        h.result(h.transcribeID, "Test")
        #expect(!String(describing: h.runs.runs).contains("Queue workers"))
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.commands("transcribe")[1]["context"]?.string == "")
    }

    @Test("screen-context evidence comes only from the matching worker result")
    func screenContextEvidence() {
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        let evidence: HelperJSON = ["tokens": 12, "promptTokens": 17, "reason": "included"]
        h.emit("result", ["requestId": "stale", "text": "Ignored", "screenContext": evidence], .speech)
        #expect(h.c.lastScreenContext == nil)
        h.emit("result", ["requestId": .string(h.transcribeID), "text": "Test", "screenContext": evidence], .speech)
        #expect(h.c.lastScreenContext == evidence)
    }

    @Test("enabled screen context is requested without a per-app allowlist")
    func screenContextWithoutAllowlist() {
        h.c.settings.screenContext = true
        h.control("start")
        let record = h.commands("record").first
        #expect(record?["screenContext"]?.bool == true)
        #expect(record?["contextApps"] == nil)
        #expect(h.commands("prepareScreenContext").count == 1)
    }

    @Test("Operator transcribes during pauses and always pastes by default")
    func pausesAndPasteByDefault() {
        #expect(h.c.settings.pauseTranscription && h.c.settings.autoPaste)
        h.loaded(); h.gesture(.double); h.emit("recording")
        #expect(h.commands("record").last?["pauseTranscription"]?.bool == true)
        h.gesture(.single); h.audio()
        h.result(h.transcribeID, "Pasted")
        #expect(h.commands("paste").count == 1)
    }

    @Test("Operator defaults to Cohere Transcribe with Whisper detecting the language")
    func cohereWithWhisperDetecting() throws {
        #expect(h.c.selected == "cohere-transcribe")
        #expect(h.commands("load").last == ["action": "load", "model": "cohere-transcribe", "detector": "none", "voiceCommands": true,
                                            "server": ["enabled": false, "address": "", "token": ""]])
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        let job = try #require(h.commands("transcribe").first)
        #expect(job["model"]?.string == "cohere-transcribe")
        #expect(job["language"]?.string == "auto")
        #expect(job["postProcessing"]?.string == "qwen35-4b")
        #expect(job["termFix"]?.bool == true)
        #expect(job["beamSize"] == nil)
        #expect(job["alternatives"] == nil)
    }

    @Test("the speech slot loads Whisper; a stored engine choice is ignored")
    func speechSlot() {
        #expect(h.channel.engines("load") == [.speech])
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.channel.engines("transcribe") == [.speech])
        h.result(h.transcribeID, "Hello there", ["seconds": 0.8, "duration": 1, "runtime": "swift"])
        #expect(h.runs.runs.first?.seconds == 0.8)
        h.emit("error", ["message": "Inference failed"], .speech)
        #expect(h.c.error == "Inference failed")
    }

    @Test("model download progress fills the status card's bar")
    func downloadProgress() {
        #expect(h.c.status == .loading)
        #expect(h.c.showsProgress)
        h.emit("progress", ["message": "Loading the speech model…"], .speech)
        #expect(h.c.downloadProgress == nil)
        h.emit("progress", ["message": "Downloading the speech model. This happens once.", "bytes": 680e6, "totalBytes": 1.6e9, "percent": 42.5], .speech)
        #expect(h.c.downloadProgress == 0.425)
        #expect(h.c.message == "Downloading the speech model. This happens once.")
        #expect(h.c.statusHint == .loading("Downloading the speech model. This happens once."))
        h.loaded()
        #expect(h.c.downloadProgress == nil)
        #expect(h.c.status == .ready)
    }

    // Recordings in memory (no audio on disk)

    @Test("a recording is transcribed from memory and released after its result")
    func transcribedFromMemory() {
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        let job = h.commands("transcribe")[0]
        #expect(job["samples"]?.int == 16000)
        #expect(job["path"] == nil)
        #expect(h.releases().isEmpty)
        h.result(h.transcribeID, "Hello")
        #expect(h.releases() == [h.transcribeID])
    }

    @Test("an error releases the recording")
    func errorReleases() {
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        let id = h.transcribeID
        h.emit("error", ["requestId": .string(id), "message": "The recording did not reach the speech engine."], .speech)
        #expect(h.releases() == [id])
        #expect(h.c.error == "The recording did not reach the speech engine.")
    }

    @Test("cancelling a recording lets operator-native free it; cancelling a transcription releases it")
    func cancellingReleases() {
        h.loaded(); h.control("start"); h.emit("recording")
        h.c.cancel()
        #expect(h.commands("cancel").count == 1)
        #expect(h.releases().isEmpty)
        h.emit("cancelled")
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        let id = h.transcribeID
        h.c.cancel()
        #expect(h.releases() == [id])
        #expect(h.channel.restarts == [.speech])
        // A late result for the cancelled recording does nothing.
        h.result(id, "Late")
        #expect(h.runs.runs.isEmpty)
    }

    @Test("stop during arming transcribes the recording once the microphone opened")
    func stopDuringArming() {
        h.loaded(); h.control("start")
        #expect(h.c.status == .arming)
        h.control("stop")
        #expect(h.commands("stop").isEmpty)
        h.emit("recording")
        #expect(h.commands("stop").count == 1)
        h.audio()
        #expect(h.commands("transcribe").first?["samples"]?.int == 16000)
    }

    @Test("a recording that ends before the model loads waits in memory, then transcribes")
    func waitsInMemory() {
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.commands("transcribe").isEmpty)
        #expect(h.c.status == .transcribing)
        #expect(h.status.statuses.last?.queued == true)
        #expect(h.releases().isEmpty)
        h.loaded()
        let job = h.commands("transcribe")[0]
        #expect(job["samples"]?.int == 16000)
        #expect(job["requestId"]?.string == h.recordID)
        #expect(h.status.statuses.last?.queued == false)
    }

    @Test("speech worker exit during a recording restarts it; the recording continues and transcribes")
    func speechExitDuringRecording() {
        h.loaded(); h.control("start"); h.emit("recording")
        let id = h.recordID
        h.emit("exited", [:], .speech)
        #expect(h.commands("cancel").isEmpty)
        #expect(h.c.status == .recording)
        #expect(h.c.loaded == nil)
        #expect(h.commands("load").count == 2)
        h.loaded()
        #expect(h.c.status == .recording)
        h.control("stop"); h.audio()
        #expect(h.transcribeID == id)
        #expect(h.commands("transcribe")[0]["samples"]?.int == 16000)
        h.result(id, "Survived")
        #expect(h.runs.runs.first?.text == "Survived")
        #expect(h.releases() == [id])
    }

    @Test("speech worker exit during transcription sends the recording again")
    func speechExitDuringTranscription() {
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stopAndWait", id: "crash"); h.audio()
        let first = h.commands("transcribe")[0]
        h.emit("exited", [:], .speech)
        #expect(h.c.status == .transcribing)
        #expect(h.releases().isEmpty)
        #expect(h.commands("load").count == 2)
        #expect(h.commands("transcribe").count == 1)
        h.loaded()
        let second = h.commands("transcribe")[1]
        #expect(second["requestId"] == first["requestId"])
        #expect(second["samples"] == first["samples"])
        // After three restarts the next exit fails it.
        for _ in 0..<2 { h.emit("exited", ["restarting": true], .speech); h.loaded() }
        #expect(h.releases().isEmpty)
        h.emit("exited", ["restarting": true], .speech)
        #expect(h.c.status == .loading)
        #expect(h.c.error.contains("speech engine kept stopping"))
        #expect(h.releases() == [first["requestId"]?.string ?? ""])
        #expect(h.reply("crash") == 500)
    }

    // Post-processing (model cleanup of dictation)

    func cleanupCommands() -> [[String]] {
        h.channel.sent.compactMap { sent in
            guard let action = sent.command["action"]?.string, ["loadCleanup", "unloadCleanup"].contains(action) else { return nil }
            return [action, sent.command["model"]?.string ?? ""]
        }
    }

    @Test("post-processing is always Qwen3.5 4B: it loads after the speech model; no setting")
    func postProcessingLoadsAfterSpeech() {
        #expect(h.c.settings.postProcessing == "qwen35-4b")
        let first = h.status.statuses.first
        #expect(first?.postProcessingModel == "qwen35-4b" && first?.postProcessingState == "loading")
        #expect(h.commands("load").count == 1)
        #expect(cleanupCommands() == [["loadCleanup", "qwen35-4b"]])
        // load, then loadCleanup.
        #expect(h.channel.sent.map { $0.command["action"]?.string ?? "" }.filter { $0 == "load" || $0 == "loadCleanup" } == ["load", "loadCleanup"])
        h.loaded()
        h.emit("cleanupProgress", ["model": "qwen35-4b", "percent": 42.5, "bytes": 1, "totalBytes": 2], .speech)
        #expect(h.c.cleanupState == CleanupModelState(model: "qwen35-4b", state: .downloading, percent: 42.5))
        h.emit("cleanupLoaded", ["model": "qwen35-4b", "seconds": 1.2], .speech)
        #expect(h.c.cleanupState == CleanupModelState(model: "qwen35-4b", state: .ready))
        // A late event of another model is ignored.
        h.emit("cleanupError", ["model": "qwen-2b", "message": "gone"], .speech)
        #expect(h.c.cleanupState?.state == .ready)
    }

    @Test("Cohere Transcribe loads with Whisper as detector; pause parts and the stop name it")
    func cohereNamesTheModel() {
        h.loaded()
        #expect(h.c.loaded == "cohere-transcribe")
        let id = h.pauseRecording(); h.pause(id)
        #expect(h.commands("preparePause").last?["model"]?.string == "cohere-transcribe")
        h.control("stop"); h.audio()
        #expect(h.commands("transcribe").last?["model"]?.string == "cohere-transcribe")
        h.result(id, "Laravel tests", ["termFix": [["heard": "Larival", "term": "Laravel"]]])
        #expect(h.runs.runs.first?.model == "cohere-transcribe")
        #expect(h.runs.runs.first?.termFix == [["heard": "Larival", "term": "Laravel"]])
        // A load that finished with another detector loads again with Whisper.
        let before = h.commands("load").count
        h.emit("loaded", ["model": "cohere-transcribe", "seconds": 0.2, "detector": "speechbrain"], .speech)
        #expect(h.commands("load").count == before + 1)
        #expect(h.commands("load").last?["detector"]?.string == "none")
    }

    @Test("The Metal engine is opt-in: load names it only when Settings turns it on")
    func cohereMetalOptIn() throws {
        #expect(!Settings().cohereMetal && h.commands("load").last?["cohereBackend"] == nil)
        h.loaded()
        var settings = h.c.settings
        settings.cohereMetal = true
        let before = h.commands("load").count
        h.c.settings = settings
        #expect(h.commands("load").count == before + 1)
        #expect(h.commands("load").last?["cohereBackend"]?.string == "metal")
        // The worker may answer with MLX (Nano, no kernels): that must not load again.
        h.emit("loaded", ["model": "cohere-transcribe", "seconds": 0.2, "detector": "none", "voiceCommands": true,
                          "cohereBackend": "mlx", "cohereFallback": "no kernels"], .speech)
        #expect(h.commands("load").count == before + 1)
        settings.cohereMetal = false
        h.c.settings = settings
        #expect(h.commands("load").count == before + 2 && h.commands("load").last?["cohereBackend"] == nil)
    }

    @Test("The Metal engine switch also loads the cleanup model again, naming the engine only when on")
    func cleanupMetalOptIn() throws {
        var settings = h.c.settings
        settings.postProcessing = "gemma4-e4b"
        h.c.settings = settings
        h.loaded()
        #expect(h.commands("loadCleanup").last?["cleanupBackend"] == nil)
        let before = h.commands("loadCleanup").count
        settings.cohereMetal = true
        h.c.settings = settings
        #expect(h.commands("loadCleanup").count == before + 1)
        #expect(h.commands("loadCleanup").last?["cleanupBackend"]?.string == "metal")
        #expect(h.commands("loadCleanup").last?["model"]?.string == "gemma4-e4b")
        // The worker may answer with MLX (another model, no kernels): that must not load again.
        h.emit("cleanupLoaded", ["model": "gemma4-e4b", "seconds": 0.5, "cleanupBackend": "mlx", "cleanupFallback": "no kernels"], .speech)
        #expect(h.commands("loadCleanup").count == before + 1)
        settings.cohereMetal = false
        h.c.settings = settings
        #expect(h.commands("loadCleanup").count == before + 2 && h.commands("loadCleanup").last?["cleanupBackend"] == nil)
        // Without a cleanup model the switch loads none.
        settings.postProcessing = "none"
        h.c.settings = settings
        let off = h.commands("loadCleanup").count
        settings.cohereMetal = true
        h.c.settings = settings
        #expect(h.commands("loadCleanup").count == off)
    }

    @Test("The Metal engine switch during a cleanup download keeps showing the download's progress")
    func cleanupMetalDuringDownload() {
        var settings = h.c.settings
        settings.postProcessing = "gemma4-e4b"
        h.c.settings = settings
        h.loaded()
        let first = h.commands("loadCleanup").last?["requestId"]?.string
        h.emit("cleanupProgress", ["model": "gemma4-e4b", "percent": 10.0, "bytes": 1, "totalBytes": 10, "requestId": .string(first ?? "")], .speech)
        #expect(h.c.cleanupState?.percent == 10.0)
        settings.cohereMetal = true
        h.c.settings = settings
        let second = h.commands("loadCleanup").last?["requestId"]?.string
        #expect(second != nil && second != first)
        // The worker keeps the running download and reports it under the newer request (ActiveRequest in the worker).
        h.emit("cleanupProgress", ["model": "gemma4-e4b", "percent": 55.0, "bytes": 5, "totalBytes": 10, "requestId": .string(second ?? "")], .speech)
        #expect(h.c.cleanupState == CleanupModelState(model: "gemma4-e4b", state: .downloading, percent: 55.0))
        // Progress still under the earlier request is stale.
        h.emit("cleanupProgress", ["model": "gemma4-e4b", "percent": 60.0, "bytes": 6, "totalBytes": 10, "requestId": .string(first ?? "")], .speech)
        #expect(h.c.cleanupState?.percent == 55.0)
        h.emit("cleanupLoaded", ["model": "gemma4-e4b", "seconds": 1.0, "cleanupBackend": "metal", "requestId": .string(second ?? "")], .speech)
        #expect(h.c.cleanupState == CleanupModelState(model: "gemma4-e4b", state: .ready))
    }

    @Test("every recording asks the worker to route it; results keep the route")
    func everyRecordingIsRouted() {
        h.loaded(); h.control("start"); h.emit("recording")
        let routing = h.commands("prepareSpeech").last
        #expect(routing?["language"]?.string == "auto")
        h.control("stop"); h.audio()
        #expect(h.transcribeID == routing?["requestId"]?.string)
        let route: HelperJSON = ["model": "cohere-transcribe", "language": "nl", "source": "live", "detector": "whisper", "detected": "nl", "probability": 0.96]
        h.result(h.transcribeID, "Dat werkt", ["language": "nl", "route": route])
        #expect(h.runs.runs.first?.language == "nl")
        #expect(h.runs.runs.first?.route == route)
        #expect(h.c.lastRoute == route)
        #expect(h.status.statuses.last?.lastRoute == route)
        // The next dictation tells the worker the previous language for a detector in doubt.
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.commands("transcribe").last?["previousLanguage"]?.string == "nl")
    }

    @Test("pause parts ask for the same post-processing")
    func pausePartsSamePostProcessing() {
        h.c.settings.whisperAlternatives = true
        let id = h.pauseRecording(); h.pause(id)
        #expect(h.commands("preparePause")[0]["postProcessing"]?.string == "qwen35-4b")
        #expect(h.commands("preparePause")[0]["alternatives"]?.bool == true)
        h.control("stop"); h.audio()
        #expect(h.commands("transcribe")[0]["postProcessing"]?.string == "qwen35-4b")
        #expect(h.commands("transcribe")[0]["alternatives"]?.bool == true)
    }

    @Test("a restarted speech worker loads the cleanup model again")
    func restartedWorkerLoadsCleanup() {
        h.loaded(); h.control("start"); h.emit("recording")
        #expect(cleanupCommands() == [["loadCleanup", "qwen35-4b"]])
        h.emit("exited", [:], .speech)
        #expect(h.commands("load").count == 2)
        #expect(cleanupCommands() == [["loadCleanup", "qwen35-4b"], ["loadCleanup", "qwen35-4b"]])
    }

    @Test("a recorded combination's toggle starts and finishes dictation")
    func toggleStartsAndFinishes() {
        h.loaded()
        h.gesture(.toggle)
        #expect(h.commands("record").count == 1)
        h.emit("recording")
        h.gesture(.toggle)
        #expect(h.commands("stop").count == 1)
        #expect(h.c.status == .transcribing)
    }

    @Test("a paste that did not land is marked Not pasted and stays on the clipboard")
    func pasteDidNotLand() {
        h.loaded(); h.control("start", paste: true); h.emit("recording"); h.control("stop"); h.audio()
        let id = h.transcribeID
        h.result(id, "Hello")
        h.emit("pasted", ["requestId": .string(id)])
        #expect(h.runs.runs.first?.delivery == .pasted)
        h.emit("pasteFailed", ["requestId": .string(id), "message": "The paste did not reach a text field. Transcript copied to your clipboard."])
        #expect(h.runs.runs.first?.delivery == .notPasted)
        #expect(h.c.message.contains("did not reach a text field"))
    }

    // Supervision: the supervisor restarts helpers; the coordinator reloads and recovers.

    @Test("an idle speech worker that stops is restarted and its model reloaded")
    func idleWorkerRestarts() {
        h.loaded()
        h.emit("exited", ["restarting": true], .speech)
        #expect(h.c.status == .loading)
        #expect(h.c.loaded == nil)
        #expect(h.commands("load").count == 1)
        h.emit("restarted", [:], .speech)
        #expect(h.commands("load").count == 2)
        h.loaded()
        #expect(h.c.status == .ready)
        #expect(h.c.error == "")
    }

    @Test("after the supervisor gives up, Retry starts the helper again")
    func retryAfterGiveUp() {
        h.loaded()
        h.emit("exited", ["restarting": false], .speech)
        h.emit("workerFailed", ["message": "The speech engine stopped 4 times within a minute. Click Retry to start it again."], .speech)
        #expect(h.c.status == .idle)
        #expect(h.c.error.contains("4 times"))
        #expect(h.c.workerFailed?.engine == .speech)
        h.c.retryWorker()
        #expect(h.channel.retries == [.speech])
        #expect(h.c.workerFailed == nil)
        h.emit("restarted", [:], .speech)
        #expect(h.commands("load").count == 2)
    }

    @Test("operator-native stopping during a recording fails it cleanly, with no stuck state")
    func nativeStopsDuringRecording() {
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stopAndWait", id: "lost")
        h.emit("exited", ["restarting": true])
        #expect(h.c.status == .ready)
        #expect(h.c.error.contains("recording was lost"))
        #expect(h.reply("lost") == 500)
        // Late audio from the old helper cannot start a transcription.
        h.audio()
        #expect(h.commands("transcribe").isEmpty)
        h.emit("restarted"); h.emit("online")
        h.control("start")
        #expect(h.commands("record").count == 2)
    }

    @Test("operator-native stopping during a transcription lets it finish; a lost paste is not stuck")
    func nativeStopsDuringTranscription() {
        h.loaded(); h.control("start", paste: true); h.emit("recording"); h.control("stop"); h.audio()
        let id = h.transcribeID
        h.emit("exited", ["restarting": true])
        #expect(h.c.status == .transcribing)
        h.result(id, "Still here")
        #expect(h.commands("paste").count == 1)
        h.emit("exited", ["restarting": true])
        #expect(h.c.status == .ready)
        #expect(h.runs.runs.first?.text == "Still here")
    }

    @Test("Operator server settings reach the worker with load and at once; results say where the models ran")
    func serverSettings() {
        var settings = DictationSettings()
        settings.server = DictationServerSettings(enabled: true, address: "gpuhost:12330", token: " abc ")
        let h = Harness(settings: settings)
        #expect(h.commands("load").last?["server"] == ["enabled": true, "address": "gpuhost:12330", "token": "abc"])
        h.loaded()
        #expect(h.commands("loadCleanup").last == ["action": "loadCleanup", "model": "qwen35-4b", "decisionContext": true, "rewrite": true])
        #expect(h.status.statuses.last?.server?.state == "connecting")
        h.emit("serverStatus", ["state": "ready", "name": "gpuhost", "address": "ws://gpuhost:12330", "latency": 4.4], .speech)
        #expect(h.c.serverStatus == ServerConnectionStatus(state: "ready", name: "gpuhost", address: "ws://gpuhost:12330", latency: 4.4))
        #expect(h.status.statuses.last?.server?.name == "gpuhost")
        h.emit("serverStatus", ["state": "unavailable", "error": "gpuhost: connection refused"], .speech)
        #expect(h.c.serverStatus?.error == "gpuhost: connection refused")
        h.c.settings.server.token = "def"
        #expect(h.commands("server").last?["server"] == ["enabled": true, "address": "gpuhost:12330", "token": "def"])
        // A result names the server and the calls that fell back.
        h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        let server: HelperJSON = ["name": "gpuhost", "calls": 3, "localCalls": 1, "fallback": "decide: no answer in time (decide)"]
        h.result(h.transcribeID, "Hello there.", ["server": server])
        #expect(h.runs.runs.first?.server == server)
        // Off: the worker drops the connection.
        h.c.settings.server.enabled = false
        #expect(h.commands("server").last?["server"]?["enabled"]?.bool == false)
        #expect(h.c.serverStatus == nil)
        #expect(h.status.statuses.last?.server == nil)
    }

    @Test("Test connection streams checks and cancels on close, restart, edits and timeout")
    func testConnection() {
        var settings = DictationSettings()
        settings.server = DictationServerSettings(enabled: true, address: "192.0.2.7:12330", token: "abc")
        let h = Harness(settings: settings)
        h.c.testServer()
        let first = h.c.serverTest!.requestId
        h.emit("serverTest", ["requestId": .string(first), "address": ["ok": true]], .speech)
        #expect(h.c.serverTest?.progress["address"]?["ok"]?.bool == true)
        #expect(h.c.serverTest?.result == nil)
        h.c.cancelServerTest()
        #expect(h.commands("cancelServerTest").last?["requestId"]?.string == first)
        h.emit("serverTest", ["requestId": .string(first), "done": true, "gpu": ["ok": true]], .speech)
        h.clock.advance(30)
        #expect(h.c.serverTest == nil)
        h.c.testServer()
        let second = h.c.serverTest!.requestId
        h.c.testServer()
        let third = h.c.serverTest!.requestId
        #expect(second != third)
        h.emit("serverTest", ["requestId": .string(second), "done": true], .speech)
        #expect(h.c.serverTest?.result == nil)
        h.emit("serverTest", ["requestId": .string(third), "done": true, "gpu": ["ok": true]], .speech)
        #expect(h.c.serverTest?.result?["gpu"]?["ok"]?.bool == true)
        h.c.settings.server.address = "other:12330"
        #expect(h.c.serverTest == nil)
        h.c.testServer()
        h.clock.advance(20)
        #expect(h.c.serverTest?.result?["error"]?.string == "The speech worker did not answer.")
        #expect(h.commands("cancelServerTest").last?["requestId"]?.string == h.c.serverTest?.requestId)
    }

    @Test("signed-in dictation sends its final text and destination once")
    func signedInUpload() {
        h.c.settings.server = DictationServerSettings(enabled: true, address: "gpuhost:12330", token: "", platform: "http://platform.test", signedIn: true)
        h.loaded()
        h.control("start")
        h.emit("recording", ["navigationContext": ["appId": "com.apple.Safari", "appName": "Safari"]])
        h.control("stop"); h.audio()
        let id = h.transcribeID
        h.result(id, "Finished transcript", ["language": "en", "duration": 12, "seconds": 0.4])
        h.result(id, "Finished transcript", ["language": "en", "duration": 12, "seconds": 0.4])
        #expect(h.uploader.uploads.count == 1)
        let run = h.uploader.uploads[0].run
        #expect(run.id == id && run.text == "Finished transcript" && run.appName == "Safari" && run.appId == "com.apple.Safari")
        #expect(run.duration == 12 && run.seconds == 0.4)
        #expect(h.uploader.uploads[0].platform == "http://platform.test")
    }

    @Test("paste carries detected language and Dictionary protected words for live cursor insertion")
    func pasteCarriesLanguageAndProtectedWords() {
        h.words.global = ["Mealou", "Conn"]
        h.loaded()
        h.control("start", paste: true)
        h.emit("recording")
        h.control("stop"); h.audio()
        let id = h.transcribeID
        h.result(id, "Mealou works.", ["language": "nl"])
        let paste = h.commands("paste").last
        #expect(paste?["language"]?.string == "nl")
        #expect(paste?["protectedWords"]?.array?.compactMap(\.string) == ["Mealou", "Conn"])
        h.emit("pasted", ["requestId": .string(id)])

        // When language is still "auto", omit it so operator-native uses its own language detection.
        h.words.global = []
        h.control("start", paste: true)
        h.emit("recording")
        h.control("stop"); h.audio()
        h.result(h.transcribeID, "Hello.")
        let autoPaste = h.commands("paste").last
        #expect(autoPaste?["language"] == nil)
        #expect(autoPaste?["protectedWords"] == nil)
    }
}
