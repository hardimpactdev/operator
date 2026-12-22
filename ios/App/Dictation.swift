import Foundation
import Observation
import SwiftUI
import UIKit

/// Records for the app's own notes and for the keyboard.
///
/// A keyboard session starts when the keyboard opens `operator://dictate`: the microphone stays on
/// in the background (iOS shows the orange dot) and the keyboard starts and stops dictations with
/// Darwin notifications until the session ends (`sessionLimit` without a dictation, or End).
@MainActor @Observable
final class Dictation {
    enum Purpose { case note, keyboard }

    static let sessionLimit: TimeInterval = 10 * 60

    private(set) var state: DictationState = .idle
    private(set) var purpose: Purpose?
    private(set) var sessionActive = false
    private(set) var level: Float = 0
    private(set) var lastError: String?
    /// The keyboard paused the running dictation (interrupted in real life).
    private(set) var paused = false
    /// Words streamed so far, while the dictation is still open.
    private(set) var preview = ""
    /// Captured length, pauses excluded. The footer clock reads this.
    private(set) var elapsed: TimeInterval = 0

    private(set) var errorID = UUID()
    private let recorder: any DictationRecording
    private let notes: NotesStore
    private var observer: SignalObserver?
    private var healthTimer: Timer?
    private var ticker: Timer?
    private var lastUse = Date()
    private var lastResult: (id: String, text: String, language: String?, seconds: Double)?
    /// The running dictation's stream to the server (stream while recording).
    private var stream: DictationStream?
    /// Snapshot at capture start, shared by streaming and every upload retry.
    private var recordingLanguage: String?
    private var recordingStarted = Date()
    private var delivered = 0
    /// Why the running dictation opened no stream ("no-server"), or nil when it did; noted in
    /// `diagnostics.lastDictation` as `streamSkipped`.
    private var streamSkipped: String?
    /// Stream text off: the audio still streams while you talk, so the stop
    /// waits only for the text, but nothing is typed or shown until the stop. A keyboard dictation
    /// then types the whole-recording text once (as before build 37; builds 37
    /// to 43 typed the phrases and a tail joined, which gained "Thank you." and stray words).
    private var quiet = false
    /// How a quiet keyboard dictation, or any in-app note, got its text: "final" (the
    /// whole-recording result of the stream) or "upload" (the stream failed; the recording was
    /// uploaded).
    private var quietSource: String?
    /// The keyboard's stop tap and the app's receipt of the stop (uptimes; the clock is the
    /// device's, so the keyboard's and the app's agree).
    private var stopTap: (tap: TimeInterval?, received: TimeInterval)?
    /// The app the running keyboard dictation types into (its bundle id): from the handoff URL,
    /// or from the keyboard's request when the session is alive. Set at every start; nil for a
    /// note or when the keyboard could not tell.
    private var recordingHost: String?
    /// The time of the last keyboard request handled (`keyboard.requestedAt`): a Start takes
    /// only a request newer than it.
    private var lastRequestAt = 0.0
    /// Whether this dictation asked the server for paragraphs and lists.
    private var layoutRequested = false
    /// How this dictation is laid out: a note (in-app, or the keyboard in Operator) as a note,
    /// text for other apps as a message.
    private var layoutStyle: OperatorServer.LayoutStyle = .message
    /// Upload recovery: the phrases the keyboard confirmed typing, joined, settled once before the
    /// upload (`settledAcknowledgement`), with the sequence it confirmed and how long the
    /// confirmation was waited for.
    private var recoveryAcknowledged: (text: String, seq: Int, waitMs: Double)?
    /// How long the upload recovery waits for the keyboard to confirm the last phrase handed over.
    static let acknowledgementWait: TimeInterval = 1
    private var lastPartialSequence = 0
    /// A live keyboard dictation whose tail was typed from the server's early `tail` message: the
    /// result id it published, and when. The final text then updates the keyboard's `lastResult`
    /// only; it is never typed again, and a failed stream does not upload. Kept by request until
    /// that request's final text or failure arrives.
    private var tailsPublished: [UUID: EarlyTail] = [:]
    private struct EarlyTail {
        let resultID: String
        let uptime: TimeInterval
        /// The language the tail was in: the final result's language when it names none (a later
        /// recording may have changed `latestLanguage` by then).
        let language: String?
    }
    /// A live note's tail (the words after its last phrase). The note is saved from the
    /// whole-recording result; this is kept only for when neither the stream nor the upload brings
    /// that result, so the note keeps every word it heard.
    private var noteTail: String?
    /// The in-app note's start (uptimes): `tap`, `recording`, `microphone`, `firstAudio`.
    private var startTiming: [String: TimeInterval] = [:]
    /// Local capture ownership; late callbacks may finish work but cannot publish into a successor.
    private var recordingID = UUID()
    /// The note this recording is writing. Nil when the dictation is for the keyboard.
    private(set) var liveNoteID: UUID?
    /// What the note footer draws. It flips on the tap, before the microphone, the note list,
    /// or transcription run, so that work cannot drop frames out of the glass morph.
    private(set) var footerLive = false
    /// A stop or cancel has taken the footer down and the capture is still closing.
    private var captureEnding = false
    /// `finish` has already handed the samples off. A second tap must not end the capture twice.
    private var captureSent = false
    /// Delayed `recorder.stop`, so closing the audio session does not land inside the morph.
    private var engineStop: DispatchWorkItem?
    /// Set when a keyboard dictation could not return to the other app. Nil when the return worked.
    private(set) var returnPrompt: String?
    func dismissReturnPrompt() { returnPrompt = nil }

    /// Used when no safe URL can restore the original host and cursor.
    func showManualReturn() {
        Diagnostics.note("return: manual guidance requested")
        returnPrompt = "Recording has started. Switch back to the app where you tapped the microphone, then stop recording on the Operator keyboard."
    }
    private var keyboardPartials: [Shared.Partial] = []
    private var latestLanguage: String?

    init(notes: NotesStore, recorder: any DictationRecording = Recorder()) {
        self.notes = notes
        self.recorder = recorder
        observer = SignalObserver([.start, .stop, .cancel, .pause, .resume, .saveNote]) { [weak self] signal in
            self?.handle(signal)
        }
        recorder.onEvent = { Diagnostics.note("microphone: \($0)") }
        (recorder as? Recorder)?.prepare()
        // A cold launch over a recording that never finished (the app died): its phrases are
        // abandoned, or a keyboard would type them. A finished result waiting to be typed stays.
        if Shared.defaults.string(forKey: Shared.Key.state) == DictationState.recording.rawValue { Shared.writePartials([]) }
        publish(.idle)
    }

    // MARK: Keyboard session

    /// The keyboard's request newer than `last`: its time (`keyboard.requestedAt`) and the app it
    /// names (`keyboard.request`), both read after a synchronize, together, so a cached earlier
    /// pair is never taken for a new request. The keyboard writes from its own process, so an
    /// older or mismatched pair is read again after a short wait, a few times; nil when no newer
    /// request shows (the dictation then has no host and no layout; a handoff URL carries its own
    /// host). A request that names no app has a nil host.
    static func freshRequest(after last: Double) async -> (at: Double, host: String?)? {
        for attempt in 0..<6 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(40)) }
            Shared.commit()
            let at = Shared.defaults.double(forKey: Shared.Key.requestedAt)
            guard at > last, let request = Shared.defaults.dictionary(forKey: Shared.Key.request),
                  let requestAt = request["at"] as? Double, abs(requestAt - at) < 0.0005 else { continue }
            let host = request["host"] as? String ?? ""
            return (at, host.isEmpty ? nil : host)
        }
        return nil
    }

    /// From `operator://dictate?host=<bundle id>`: start a session and record at once (you tapped the
    /// keyboard's mic), then send you back to the app you were typing in, where the keyboard shows
    /// the recording and stops it. Without a known host you go back yourself.
    func openedFromKeyboard(host: String?) {
        Diagnostics.note("keyboard handoff: host \(host ?? "unknown"), app state \(UIApplication.shared.applicationState.rawValue)")
        Task {
            guard await ensureMicrophone() else { return }
            // A session can outlive its microphone (the app was suspended): start it again.
            if !sessionActive || !recorder.running { startSession() }
            guard sessionActive else { return }
            Shared.commit()
            lastRequestAt = max(lastRequestAt, Shared.defaults.double(forKey: Shared.Key.requestedAt))
            recordingHost = host
            begin(.keyboard)
            if host == Shared.appBundleID {
                returnPrompt = nil
            } else {
                await returnToHost(host)
            }
        }
    }

    /// Opens the app the keyboard was typing in. Operator stays, with `returnPrompt`, when that app
    /// is not known or iOS will not open it. The automatic return is the brief switch away.
    private func returnToHost(_ host: String?) async {
        guard let host else {
            Diagnostics.note("return: the keyboard did not name the host app")
            showManualReturn()
            return
        }
        guard let back = KnownAppSchemes.returnURL(forHostId: host) else {
            Diagnostics.note("return: no URL for \(host)")
            showManualReturn()
            return
        }
        // Wait until Operator is active. Opening too early (or during the microphone prompt) fails,
        // and the failure used to be ignored, so you stayed here with no explanation.
        var waits = 0
        while UIApplication.shared.applicationState != .active && waits < 30 {
            try? await Task.sleep(for: .milliseconds(100))
            waits += 1
        }
        try? await Task.sleep(for: .milliseconds(250))
        let opened = await UIApplication.shared.open(back)
        if opened {
            Diagnostics.note("return: opened \(host)")
            returnPrompt = nil
        } else {
            Diagnostics.note("return: iOS refused to open \(host)")
            showManualReturn()
        }
    }

    func startSession() {
        do {
            try recorder.start()
        } catch {
            Diagnostics.note("session: microphone did not start: \(error.localizedDescription)")
            if sessionActive { endSession() }
            fail("Could not start the microphone: \(error.localizedDescription)")
            return
        }
        sessionActive = true
        lastUse = Date()
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSession() }
        }
        checkSession()
    }

    /// Ends the keyboard session: its microphone and heartbeat stop, and a recording is dropped.
    /// A request that waits for its result is kept until it succeeds or fails (the session's End
    /// button, or a microphone taken away by a call, must not lose a dictation already stopped).
    func endSession() {
        // Stop was accepted (its copy of the samples may still be on its way) or a result is
        // pending: Stop owns the samples and the request ID.
        let pending = captureSent || state == .transcribing
        if !pending { recordingID = UUID() }
        if state == .recording, !pending { _ = recorder.endCapture(); dropStream() }
        setPaused(false)
        ticker?.invalidate()
        ticker = nil
        healthTimer?.invalidate()
        healthTimer = nil
        recorder.stop()
        sessionActive = false
        returnPrompt = nil
        Shared.defaults.set(0, forKey: Shared.Key.heartbeat)
        guard !pending else { return }
        purpose = nil
        publish(.idle)
    }

    private func checkSession() {
        guard sessionActive, checkMicrophone() else { return }
        Shared.defaults.set(Date().timeIntervalSince1970, forKey: Shared.Key.heartbeat)
        if state == .idle, Date().timeIntervalSince(lastUse) > Self.sessionLimit { endSession() }
    }

    private var lastMeterPush = -TimeInterval.infinity
    private var sharedLevel: Float?
    private func tick() {
        guard state == .recording else { return }
        level = paused ? 0 : recorder.level
        let captured = recorder.capturedSeconds
        let secondChanged = Int(captured) != Int(elapsed)
        if secondChanged { elapsed = captured }
        let now = ProcessInfo.processInfo.systemUptime
        if sessionActive {
            if secondChanged { Shared.defaults.set(captured, forKey: Shared.Key.elapsed) }
            if secondChanged || (sharedLevel != level && now - lastMeterPush >= 0.04) {
                Shared.defaults.set(level, forKey: Shared.Key.level)
                sharedLevel = level
                lastMeterPush = now
                Signal.meter.post()
            }
        }
        RecordingLive.ingest(recorder.drainLoudness(), paused: paused)
        RecordingLive.sample(level: level, audioAge: recorder.silentFor, paused: paused)
        RecordingLive.sync(recording: true, paused: paused, elapsed: captured)
    }

    /// Every second in a keyboard session: the microphone must deliver audio. iOS stops it for a
    /// call, Siri or another app; `Recorder` starts it again when it can. When it cannot, the
    /// session ends, so the keyboard opens the app on the next tap instead of recording nothing.
    /// False when the session ended.
    private func checkMicrophone() -> Bool {
        let silent = recorder.silentFor
        guard !recorder.running || silent > 2 else { return true }
        Diagnostics.note("session: microphone \(recorder.running ? "silent for \(Int(silent)) s" : "stopped") while \(state.rawValue)")
        if (try? recorder.start()) != nil, recorder.running, silent <= 2 { return true }
        if state == .recording { return true }  // the stop transcribes what was captured
        endSession()
        return false
    }

    private func handle(_ signal: Signal) {
        switch signal {
        case .start:
            if !sessionActive {
                // Our own keyboard can ask the already-visible app to start its first
                // session without opening a URL and disturbing the focused field.
                guard UIApplication.shared.applicationState == .active else { return }
                openedFromKeyboard(host: Shared.appBundleID)
                return
            }
            if !recorder.running {
                // In the background iOS does not let the app turn the microphone on again.
                if (try? recorder.start()) == nil || !recorder.running {
                    Diagnostics.note("start: the microphone is off; session ended")
                    endSession()
                    fail("The microphone was turned off. Tap the mic again to open Operator.")
                    return
                }
            }
            // The keyboard may be in another app than the last dictation's: its request names
            // the app. The request is read fresh, after a synchronize, and counts only when it
            // is newer than the last one handled.
            Task {
                let request = await Self.freshRequest(after: lastRequestAt)
                if let request { lastRequestAt = request.at }
                recordingHost = request?.host
                guard sessionActive else { return }
                begin(.keyboard)
            }
        case .stop:
            let received = ProcessInfo.processInfo.systemUptime
            Shared.commit()
            let tap = Shared.defaults.double(forKey: Shared.Key.stopTapUptime)
            stopTap = (tap > 0 && tap <= received && received - tap < 10 ? tap : nil, received)
            finish()
        case .cancel:
            if state == .recording {
                cancelRecording()
            } else if state != .transcribing {
                // Cancel drops a recording. After Stop the request finishes on its own (a lock-screen
                // Cancel can arrive just after Stop): it must not unlock a note still waiting.
                purpose = nil
                setPaused(false)
                publish(.idle)
            }
        case .pause, .resume:
            guard state == .recording else { return }
            recorder.setPaused(signal == .pause)
            setPaused(signal == .pause)
            lastUse = Date()
            Signal.changed.post()
            RecordingLive.sync(recording: true, paused: paused, elapsed: recorder.capturedSeconds)
        case .saveNote:
            if let result = lastResult, result.id == Shared.defaults.string(forKey: Shared.Key.noteRequestID) {
                notes.add(result.text, language: result.language, audioSeconds: result.seconds)
                lastResult = nil
            }
        case .changed, .meter, .keyboardSetupCheck, .keyboardSetupPresent, .keyboardSetupGranted, .keyboardSetupDenied:
            break
        }
    }

    // MARK: Recording

    /// The dictate button: start a note, or stop the one that is recording.
    /// The footer morph runs on its own. Capture and transcription start on a later turn.
    func toggleNote() {
        if footerLive || state == .recording {
            guard !captureEnding else { return }
            captureEnding = true
            releaseFooter()
            Task { @MainActor in
                await Task.yield()
                if self.state == .recording {
                    self.finish()
                } else {
                    self.captureEnding = false
                }
            }
            return
        }
        guard state != .transcribing, !captureEnding else { return }
        guard OperatorServer.current != nil, !notes.requiresSignIn else {
            fail("Connect to an Operator server to record a note.")
            return
        }
        let tap = ProcessInfo.processInfo.systemUptime
        let granted = recorder.permissionGranted
        Task { @MainActor in
            // The system permission sheet has to finish before the footer moves. Once it has
            // (or when it was granted before), nothing waits: not the microphone, not the server.
            if !granted { guard await self.ensureMicrophone() else { return } }
            self.startTiming = ["tap": tap]
            guard !self.footerLive, self.state != .recording, !self.captureEnding else { return }
            self.footerLive = true
            await Task.yield()
            guard !self.captureEnding else { return }
            self.openNoteCapture()
        }
    }

    /// Drop the recording. A note that already received words is removed with it.
    func cancelRecording() {
        guard state == .recording, !captureEnding else { return }
        captureEnding = true
        releaseFooter()
        Task { @MainActor in
            await Task.yield()
            self.performCancel()
        }
    }

    /// Puts the idle footer up. Safe to call twice.
    private func releaseFooter() {
        if !sessionActive {
            ticker?.invalidate()
            ticker = nil
        }
        footerLive = false
    }

    /// Shows the note as recording at once and opens the microphone behind it (2026-11-11: the
    /// session activation ran first on the main thread and held the recording state back). The
    /// capture is armed before the engine runs, so it keeps the first samples the engine delivers.
    private func openNoteCapture() {
        cancelEngineStop()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { begin(.note) }
        startTiming["recording"] = ProcessInfo.processInfo.systemUptime
        let requestID = recordingID
        recorder.startInBackground { [weak self] error in
            guard let self else { return }
            if error == nil { self.startTiming["microphone"] = ProcessInfo.processInfo.systemUptime }
            guard let error, self.recordingID == requestID, self.state == .recording else { return }
            Diagnostics.note("dictation: microphone did not start: \(error.localizedDescription)")
            self.footerLive = false
            self.performCancel()
            self.fail("Could not start the microphone: \(error.localizedDescription)")
        }
    }

    /// The duration key: mute the microphone, or open it again.
    func togglePause() {
        guard state == .recording else { return }
        let next = !paused
        recorder.setPaused(next)
        setPaused(next)
        lastUse = Date()
        Signal.changed.post()
        RecordingLive.sync(recording: true, paused: paused, elapsed: recorder.capturedSeconds)
    }

    private func begin(_ purpose: Purpose) {
        // One request at a time: a note or a quiet dictation is not done until its whole-recording
        // result (or its failure) arrives, and a new recording must not take its note, its
        // language or its upload recovery. The keyboard already ignores its mic while transcribing.
        guard state != .recording, state != .transcribing else { return }
        cancelEngineStop()
        self.purpose = purpose
        lastUse = Date()
        preview = ""
        delivered = 0
        lastPartialSequence = 0
        recordingID = UUID()
        let requestID = recordingID
        liveNoteID = nil
        keyboardPartials = []
        latestLanguage = nil
        Shared.defaults.set(UUID().uuidString, forKey: Shared.Key.partialEpoch)
        Shared.writePartials([])
        recordingLanguage = TranscriptionLanguage.current
        recoveryAcknowledged = nil
        // The server is resolved here, before any audio is captured, and the stream opens with
        // the first samples; the reason for not streaming is kept for the diagnostics.
        DictationLog.mergeInsertion()
        let server = OperatorServer.current
        // The setting decides only what shows while you talk; the audio always streams.
        quiet = !Shared.defaults.bool(forKey: Shared.Key.streamPhrases)
        quietSource = nil
        noteTail = nil
        stopTap = nil
        streamSkipped = server == nil ? "no-server" : nil
        if let streamSkipped {
            Diagnostics.note("dictation: no stream for this \(purpose == .note ? "note" : "keyboard") dictation (\(streamSkipped))")
        }
        // Paragraphs and lists: by the app this dictation types into, or the Notes setting.
        if purpose == .note { recordingHost = nil }
        layoutRequested = Shared.wantsLayout(host: purpose == .note ? Shared.appBundleID : recordingHost, note: purpose == .note)
        layoutStyle = purpose == .note || recordingHost == Shared.appBundleID ? .note : .message
        // Stream text on: phrases while you talk (typed, or shown in the note). Off: nothing until
        // the stop, and what is typed or saved is the whole-recording text.
        let stream: DictationStream? = streamSkipped == nil
            ? server?.stream(pause: OperatorServer.phrasePause(), language: recordingLanguage, layout: layoutRequested, style: layoutStyle,
                             live: !quiet) : nil
        stream?.onPartial = { [weak self] partial in
            await MainActor.run {
                guard let self, self.recordingID == requestID else { return }
                self.received(partial)
            }
        }
        stream?.onTail = { [weak self] tail in
            await MainActor.run {
                guard let self, self.recordingID == requestID else { return }
                self.receivedTail(tail, stopRequest: requestID)
            }
        }
        self.stream = stream
        recorder.beginCapture(sink: stream.map { stream in { stream.append($0) } })
        recordingStarted = Date()
        setPaused(false)
        Shared.defaults.set(0, forKey: Shared.Key.elapsed)
        if purpose == .note {
            liveNoteID = notes.add("", language: nil, audioSeconds: nil, live: true).id
        }
        publish(.recording)
        ticker?.invalidate()
        sharedLevel = nil
        ticker = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    private func finish() {
        guard state == .recording, let purpose, !captureSent else { return }
        returnPrompt = nil
        captureSent = true
        captureEnding = true
        releaseFooter()
        // Before the microphone may stop below: was it delivering audio at all?
        let microphoneDead = !recorder.running || recorder.silentFor > 1
        startTiming["firstAudio"] = recorder.firstCaptureUptime
        let stopUptime = ProcessInfo.processInfo.systemUptime
        if stopTap == nil || stopUptime - stopTap!.received > 1 { stopTap = (nil, stopUptime) }
        let held = Date().timeIntervalSince(recordingStarted)
        setPaused(false)
        let stream = self.stream
        let language = recordingLanguage
        self.stream = nil
        lastUse = Date()
        if !sessionActive {
            ticker?.invalidate()
            ticker = nil
        }
        // Stop owns the samples before End can stop the microphone. Only upload needs a WAV.
        let samples = recorder.endCapture()
        if !sessionActive { scheduleEngineStop() }
        finishCaptured(purpose: purpose, samples: samples, microphoneDead: microphoneDead, held: held, stream: stream, language: language, stopUptime: stopUptime)
    }

    private func finishCaptured(purpose: Purpose, samples: [Int16], microphoneDead: Bool, held: TimeInterval, stream: DictationStream?, language: String?, stopUptime: TimeInterval) {
        let seconds = Double(samples.count) / Recorder.rate
        let captureClosed = ProcessInfo.processInfo.systemUptime
        guard seconds >= 0.3 else {
            stream?.cancel()
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if purpose == .note, let id = liveNoteID { notes.delete(id) }
                liveNoteID = nil
            }
            // A tap-and-stop is dropped quietly; a microphone that delivered nothing is an error.
            if microphoneDead {
                Diagnostics.note("dictation: \(String(format: "%.1f", held)) s recorded, \(String(format: "%.2f", seconds)) s of audio, the microphone delivered nothing")
                fail("Operator heard nothing: the microphone was off. Try again.")
            } else {
                publish(.idle)
            }
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { publish(.transcribing) }
        // Keep running if the user leaves the app mid-request.
        let requestID = recordingID
        let task = UIApplication.shared.beginBackgroundTask()
        Task {
            defer { UIApplication.shared.endBackgroundTask(task) }
            guard recordingID == requestID else { return }
            guard let server = OperatorServer.current else {
                fail("Set the Operator server in Settings.")
                return
            }
            do {
                let transcript = try await transcribe(server, stream: stream, samples: samples, seconds: seconds, language: language, stopUptime: stopUptime, captureClosed: captureClosed)
                if let early = tailsPublished.removeValue(forKey: requestID) {
                    // The keyboard already has the tail. The whole text only replaces what a
                    // later Save as note keeps; nothing is typed again.
                    let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty, lastResult?.id == early.resultID {
                        lastResult = (early.resultID, text, transcript.language ?? early.language, seconds)
                    }
                    guard recordingID == requestID else { return }
                    DictationLog.update([
                        "stopToPublicationMs": (early.uptime - stopUptime) * 1000,
                        "stopToFinalMs": (ProcessInfo.processInfo.systemUptime - stopUptime) * 1000,
                        "tailFirst": true, "resultID": early.resultID,
                        "quietSource": quietSource as Any? ?? NSNull()])
                    DictationLog.archive()
                    return
                }
                if purpose == .note {
                    // The note is the whole-recording text. With no words the note keeps what it
                    // has: the phrases shown while you talked, or nothing.
                    guard recordingID == requestID else { return }
                    let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        if let liveNoteID {
                            notes.update(liveNoteID, text: text, language: transcript.language ?? latestLanguage, audioSeconds: seconds)
                        } else {
                            notes.add(text, language: transcript.language ?? latestLanguage, audioSeconds: seconds)
                        }
                    }
                    quietSource = transcript.partials != nil ? "final" : "upload"
                    self.purpose = nil
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { self.publish(.idle) }
                    DictationLog.update([
                        "stopToPublicationMs": (ProcessInfo.processInfo.systemUptime - stopUptime) * 1000,
                        "quietSource": quietSource as Any? ?? NSNull()])
                    DictationLog.archive()
                    return
                }
                guard recordingID == requestID else { return }
                var resultID: String?
                let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let tail = Shared.insertable(transcript.tail ?? "")  // a laid-out tail may start a paragraph or item
                let streamed = transcript.partials != nil
                let spoken = text.isEmpty ? preview : text
                switch purpose {
                case .note:
                    break  // saved above
                case .keyboard:
                    // Streamed: the server's tail is what follows the phrases it already sent.
                    // Uploaded after a failed stream: the whole recording came back, so type only
                    // what follows the phrases the keyboard confirmed inserting (`recovered`).
                    // `spoken` is kept for the keyboard: if no phrase landed, it types the whole
                    // transcript instead.
                    let insert: String
                    if streamed {
                        // Quiet: nothing was typed while recording, so the whole text goes in.
                        insert = delivered > 0 && !quiet ? tail : text
                        if quiet { quietSource = "final" }
                    } else {
                        insert = recoveredInsert(transcript: transcript)
                    }
                    if spoken.isEmpty && insert.isEmpty {
                        Diagnostics.note("dictation: \(String(format: "%.1f", seconds)) s transcribed to nothing")
                        fail("No words came back. Try again.")
                        return
                    }
                    let id = UUID().uuidString
                    resultID = id
                    lastResult = (id, spoken, transcript.language ?? latestLanguage, seconds)
                    Shared.writeResult(Shared.DictationResult(
                        id: id, text: insert, spoken: spoken,
                        language: transcript.language ?? latestLanguage,
                        at: Date().timeIntervalSince1970, publishedUptime: ProcessInfo.processInfo.systemUptime))
                }
                self.purpose = nil
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { self.publish(.idle) }
                DictationLog.update([
                    "stopToPublicationMs": (ProcessInfo.processInfo.systemUptime - stopUptime) * 1000,
                    "resultID": resultID as Any? ?? NSNull(),
                    "quietSource": quietSource as Any? ?? NSNull()])
                DictationLog.archive()
            } catch {
                if let early = tailsPublished.removeValue(forKey: requestID) {
                    // The tail is typed; only the whole text for Save as note is missing. No
                    // upload and no error: the keyboard must not type anything again.
                    Diagnostics.note("dictation: \(String(format: "%.1f", seconds)) s, tail typed, final text failed: \(error.localizedDescription)")
                    if recordingID == requestID {
                        DictationLog.update(["stopToPublicationMs": (early.uptime - stopUptime) * 1000, "tailFirst": true,
                                             "resultID": early.resultID, "quietSource": quietSource as Any? ?? NSNull()])
                        DictationLog.archive()
                    }
                    return
                }
                guard recordingID == requestID else { return }
                // Neither the stream nor the upload brought the whole text: a live note keeps its
                // phrases and the tail that came, so no word it heard is lost.
                if purpose == .note, let liveNoteID, let noteTail, !noteTail.isEmpty,
                   let current = notes.notes.first(where: { $0.id == liveNoteID })?.text {
                    notes.update(liveNoteID, text: Self.join(current, noteTail), language: latestLanguage, audioSeconds: seconds)
                }
                DictationLog.archive()
                Diagnostics.note("dictation: \(String(format: "%.1f", seconds)) s not transcribed: \(error.localizedDescription)")
                self.fail(error.localizedDescription)
            }
        }
    }

    /// Removes the note after the footer is already idle. The sample copy does not run on the morph.
    private func performCancel() {
        returnPrompt = nil
        guard state == .recording, !captureSent else {
            captureEnding = false
            return
        }
        captureSent = true
        recordingID = UUID()
        dropStream()
        let id = liveNoteID
        let notePurpose = purpose
        let stopEngine = !sessionActive
        if !sessionActive {
            ticker?.invalidate()
            ticker = nil
        }
        let recorder = self.recorder
        DispatchQueue.global(qos: .userInitiated).async {
            _ = recorder.endCapture()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if stopEngine { self.scheduleEngineStop() }
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        if notePurpose == .note, let id { self.notes.delete(id) }
                        self.liveNoteID = nil
                        self.purpose = nil
                        self.setPaused(false)
                        self.publish(.idle)
                    }
                }
            }
        }
    }

    /// Closes the audio session after the footer spring. A new note cancels this.
    private func scheduleEngineStop() {
        engineStop?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.footerLive, self.state != .recording else { return }
                self.recorder.stop()
            }
        }
        engineStop = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34, execute: item)
    }

    private func cancelEngineStop() {
        engineStop?.cancel()
        engineStop = nil
    }

    /// The streamed dictation's text; when the stream failed, the kept recording is uploaded
    /// (every address in turn). The outcome is noted for tests (`diagnostics.lastDictation`).
    private func transcribe(_ server: OperatorServer, stream: DictationStream?, samples: [Int16], seconds: Double, language: String?, stopUptime: TimeInterval, captureClosed: TimeInterval) async throws -> OperatorServer.Transcript {
        let requestID = recordingID
        let stopped = Date()
        var note: [String: Any] = ["at": stopped.timeIntervalSince1970, "audioSeconds": seconds,
                                 "id": requestID.uuidString, "quiet": quiet,
                                 "captureCloseMs": (captureClosed - stopUptime) * 1000,
                                 "purpose": purpose == .note ? "note" : "keyboard", "layout": layoutRequested,
                                 "layoutStyle": layoutStyle.rawValue,
                                 "host": purpose == .note ? Shared.appBundleID : recordingHost ?? "unknown"]
        if stream == nil { note["streamSkipped"] = streamSkipped ?? "dropped" }
        if let stopTap, let tap = stopTap.tap { note["tapToStopMs"] = (stopTap.received - tap) * 1000 }
        // The record tap to the note showing as recording, to the open microphone, and to the
        // first captured samples (notes started in the app only).
        if purpose == .note, let tap = startTiming["tap"] {
            if let at = startTiming["recording"] { note["recordTapToRecordingMs"] = (at - tap) * 1000 }
            if let at = startTiming["microphone"] { note["recordTapToMicrophoneMs"] = (at - tap) * 1000 }
            if let at = startTiming["firstAudio"] { note["recordTapToFirstAudioMs"] = (at - tap) * 1000 }
        }
        let upload = UploadMetrics()
        defer {
            note["stopToText"] = Date().timeIntervalSince(stopped)
            note["stopToReceiptMs"] = (ProcessInfo.processInfo.systemUptime - stopUptime) * 1000
            if let values = stream?.timingSnapshot {
                for (key, value) in values {
                    note[key + "FromStopMs"] = (value - stopUptime) * 1000
                }
                // From the socket's creation (at the recording's start): handshake and `ready`.
                if let created = values["created"] {
                    if let open = values["socketOpen"] { note["socketOpenMs"] = (open - created) * 1000 }
                    if let ready = values["ready"] { note["readyMs"] = (ready - created) * 1000 }
                }
            }
            for (key, value) in upload.snapshot {
                if key == "uploadReusedConnection" || key == "uploadTransactions" { note[key] = value }
                else { note[key + "FromStopMs"] = (value - stopUptime) * 1000 }
            }
            if recordingID == requestID { UserDefaults.standard.set(note, forKey: "diagnostics.lastDictation") }
            if recordingID == requestID, note["streamError"] != nil {
                Diagnostics.note("dictation: \(String(format: "%.1f", seconds)) s, stream failed (\(note["streamError"]!)), \(note["path"]!)")
            }
        }
        if let stream {
            do {
                let transcript = try await stream.finish(samples: samples.count)
                note["path"] = "stream"
                Self.noteLayout(transcript, into: &note)
                return transcript
            } catch {
                note["streamError"] = error.localizedDescription
                if tailsPublished[requestID] != nil {
                    // The keyboard typed the tail: an upload would type it again.
                    note["path"] = "stream-tail"
                    throw error
                }
            }
        }
        note["path"] = "upload"
        // A keyboard dictation settles now what the keyboard already typed (no phrase can come
        // after a failed stream): the whole recording may be laid out only when nothing was typed;
        // else the plain transcript comes back and only what follows the typed phrases is laid
        // out, with them as read-only context, so no typed item is typed again.
        let acknowledged = purpose == .keyboard ? await settledAcknowledgement() : ""
        if let recoveryAcknowledged { note["recoveryWaitMs"] = recoveryAcknowledged.waitMs }
        let wholeLayout = layoutRequested && acknowledged.isEmpty
        let wav = await Task.detached(priority: .userInitiated) { Recorder.wav(samples) }.value
        var transcript: OperatorServer.Transcript
        do {
            transcript = try await server.transcribe(wav: wav, language: language, layout: wholeLayout, style: layoutStyle, metrics: upload)
        } catch {
            // One more try after a moment (a network that was switching between Wi-Fi and cellular).
            note["uploadError"] = error.localizedDescription
            try await Task.sleep(for: .seconds(2))
            note["path"] = "upload-retry"
            transcript = try await server.transcribe(wav: wav, language: language, layout: wholeLayout, style: layoutStyle, metrics: upload)
        }
        Self.noteLayout(transcript, into: &note)
        if layoutRequested, !acknowledged.isEmpty {
            let remainder = Self.recoveredRemainder(transcript: transcript.text, acknowledged: acknowledged).text
            if !remainder.isEmpty {
                do {
                    let laid = try await server.layout(text: remainder, context: acknowledged, language: transcript.language ?? language, style: layoutStyle)
                    transcript.tail = laid.text
                    Self.noteLayout(laid, into: &note)
                } catch {
                    // The plain remainder is typed instead.
                    note["layoutError"] = error.localizedDescription
                    note["laidOut"] = false
                }
            }
        }
        return transcript
    }

    /// The sequence of the last phrase the keyboard confirmed typing for this dictation's epoch
    /// (`keyboard.insertedPartialSeq`); 0 when none, or when it typed a whole result instead.
    private func confirmedSequence() -> Int {
        Shared.commit()
        let epoch = Shared.defaults.string(forKey: Shared.Key.partialEpoch) ?? ""
        guard Shared.defaults.string(forKey: "keyboard.partialEpoch") == epoch else { return 0 }
        let seq = Shared.defaults.integer(forKey: "keyboard.insertedPartialSeq")
        return seq < 1_000_000 ? seq : 0
    }

    /// Upload recovery: exactly one side owns each streamed phrase. The keyboard may still be
    /// typing the last phrase handed over when the stream fails, so this waits, at most
    /// `acknowledgementWait`, for its confirmation of every phrase delivered; then the phrases it
    /// did not confirm are withdrawn (`acknowledgedText`), and a confirmation that lands while they
    /// are withdrawn still counts, since the keyboard typed them. Settled once per dictation.
    private func settledAcknowledgement() async -> String {
        if let recoveryAcknowledged { return recoveryAcknowledged.text }
        let started = Date()
        let last = keyboardPartials.last?.seq ?? 0
        let end = started.addingTimeInterval(Self.acknowledgementWait)
        var sequence = confirmedSequence()
        while sequence < last, Date() < end {
            try? await Task.sleep(for: .milliseconds(50))
            sequence = confirmedSequence()
        }
        let withdrawn = keyboardPartials.filter { $0.seq > sequence }
        var acknowledged = acknowledgedText(through: sequence)
        if !withdrawn.isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
            sequence = confirmedSequence()
            let typed = withdrawn.filter { $0.seq <= sequence }
            if !typed.isEmpty {
                keyboardPartials += typed
                Shared.writePartials(keyboardPartials)
                Shared.commit()
                acknowledged = keyboardPartials.reduce("") { Self.join($0, $1.text) }
                Diagnostics.note("dictation: upload recovery, \(typed.count) phrase(s) confirmed while withdrawn")
            }
        }
        recoveryAcknowledged = (acknowledged, sequence, Date().timeIntervalSince(started) * 1000)
        return acknowledged
    }

    /// The server's layout answer in the diagnostics: `laidOut`, whether it changed the text (from
    /// build 34 servers; older ones said only that it ran), and `serverLayoutRequested`, whether it ran.
    private static func noteLayout(_ transcript: OperatorServer.Transcript, into note: inout [String: Any]) {
        note["laidOut"] = transcript.layout ?? false
        if let ran = transcript.layoutRequested { note["serverLayoutRequested"] = ran }
    }

    /// The phrases the keyboard confirmed inserting for this dictation (`keyboard.insertedPartialSeq`
    /// for this dictation's epoch), joined. Phrases the keyboard never typed are withdrawn, so a
    /// keyboard that appears later types the full result once instead of a stale phrase and then
    /// the full result.
    private func acknowledgedText(through sequence: Int) -> String {
        if let recoveryAcknowledged { return recoveryAcknowledged.text }
        let confirmed = keyboardPartials.filter { $0.seq <= sequence }
        if confirmed.count < keyboardPartials.count {
            keyboardPartials = confirmed
            Shared.writePartials(keyboardPartials)
            Shared.commit()
        }
        return confirmed.reduce("") { Self.join($0, $1.text) }
    }

    /// Upload recovery after a failed stream: the text to type after the phrases the keyboard
    /// confirmed inserting (`acknowledgedText`). Never drops text: with no confirmed phrase the
    /// full transcript goes out, and a transcript that does not start with the confirmed text is
    /// cut after the longest common run of normalised words. When the server laid that remainder
    /// out (`tail`), the laid-out text is typed. The case is noted in `diagnostics.lastDictation`
    /// ("recovery").
    private func recoveredInsert(transcript: OperatorServer.Transcript) -> String {
        let acknowledged = recoveryAcknowledged?.text ?? acknowledgedText(through: confirmedSequence())
        let recovery = Self.recoveredRemainder(transcript: transcript.text, acknowledged: acknowledged)
        let text = transcript.tail.map(Shared.insertable) ?? recovery.text
        var note = UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation") ?? [:]
        note["recovery"] = recovery.how
        note["recoveryAcknowledgedSeq"] = recoveryAcknowledged?.seq ?? 0
        note["recoveryAcknowledgedChars"] = acknowledged.count
        note["recoveryInsertChars"] = text.count
        UserDefaults.standard.set(note, forKey: "diagnostics.lastDictation")
        Diagnostics.note("dictation: upload recovery (\(recovery.how)), \(acknowledged.count) chars confirmed, \(text.count) to type")
        return text
    }

    /// What of `transcript` follows `acknowledged`: everything when nothing was acknowledged;
    /// the rest after the exact prefix; else the rest after the longest common run of normalised
    /// words (case, punctuation and spacing ignored), which is the whole transcript when no word
    /// matches. The remainder keeps the transcript's own spelling and punctuation.
    static func recoveredRemainder(transcript: String, acknowledged: String) -> (text: String, how: String) {
        let acknowledged = acknowledged.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !acknowledged.isEmpty else { return (transcript, "full") }
        if transcript.hasPrefix(acknowledged) {
            return (String(transcript.dropFirst(acknowledged.count)).trimmingCharacters(in: .whitespacesAndNewlines), "exact-prefix")
        }
        let words = Self.words(transcript)
        let known = Self.words(acknowledged).map(\.normalised)
        var common = 0
        while common < known.count, common < words.count, words[common].normalised == known[common] { common += 1 }
        guard common > 0 else { return (transcript, "full-no-match") }
        guard common < words.count else { return ("", common == known.count ? "normalised-prefix" : "normalised-partial") }
        let rest = String(transcript[words[common].range.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (rest, common == known.count ? "normalised-prefix" : "normalised-partial")
    }

    /// The words of `text` (runs of letters and digits) with their ranges and a normalised form.
    private static func words(_ text: String) -> [(range: Range<String.Index>, normalised: String)] {
        var out: [(Range<String.Index>, String)] = []
        var start: String.Index?
        var index = text.startIndex
        func close(_ end: String.Index) {
            if let s = start {
                out.append((s..<end, text[s..<end].folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()))
                start = nil
            }
        }
        while index < text.endIndex {
            if text[index].isLetter || text[index].isNumber {
                if start == nil { start = index }
            } else {
                close(index)
            }
            index = text.index(after: index)
        }
        close(text.endIndex)
        return out.map { (range: $0.0, normalised: $0.1) }
    }

    /// A phrase arrived while the dictation is still open.
    private func received(_ partial: DictationStream.Partial) {
        // Stream text off: an older server's phrases (builds 37 to 43) are ignored before anything
        // changes, so an empty result cannot type them.
        guard !quiet else { return }
        let piece = partial.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state == .recording || state == .transcribing, !piece.isEmpty else { return }
        guard partial.seq > lastPartialSequence else { return }
        lastPartialSequence = partial.seq
        delivered += 1
        if let language = partial.language { latestLanguage = language }
        preview = Self.join(preview, piece)
        switch purpose {
        case .note:
            if let id = liveNoteID, let existing = notes.notes.first(where: { $0.id == id })?.text {
                notes.update(id, text: Self.join(existing, piece), language: latestLanguage, live: true)
            } else {
                liveNoteID = notes.add(piece, language: latestLanguage, audioSeconds: nil, live: true).id
            }
        case .keyboard:
            keyboardPartials.append(Shared.Partial(seq: partial.seq, text: piece, language: partial.language))
            Shared.writePartials(keyboardPartials)
            Shared.commit()  // before the signal, so the keyboard cannot read the previous phrases
            Signal.changed.post()
        case nil:
            break
        }
    }

    /// The server's early tail, after the stop (live streams only): a keyboard dictation that
    /// already typed phrases types it now instead of waiting for the passes over the whole
    /// recording. `spoken` is the phrases and the tail, so a keyboard that lost a phrase still
    /// types the whole text. A note keeps the tail only for a failed final (`noteTail`): it is
    /// saved from the whole-recording result. Dictations with no phrase delivered get no tail and
    /// wait for the final text.
    private func receivedTail(_ tail: DictationStream.Tail, stopRequest: UUID) {
        // Stream text off: an older server's tail (builds 37 to 43) is ignored before anything changes.
        guard !quiet, state == .transcribing, delivered > 0, tailsPublished[stopRequest] == nil else { return }
        if purpose == .note {
            noteTail = Shared.insertable(tail.text)
            return
        }
        guard purpose == .keyboard else { return }
        let insert = Shared.insertable(tail.text)  // a laid-out tail may start a paragraph or item
        let spoken = Self.join(preview, insert)
        guard !spoken.isEmpty || !insert.isEmpty else { return }  // the final path reports "No words"
        if let language = tail.language { latestLanguage = language }
        let id = UUID().uuidString
        let now = ProcessInfo.processInfo.systemUptime
        tailsPublished[stopRequest] = EarlyTail(resultID: id, uptime: now, language: latestLanguage)
        lastResult = (id, spoken, latestLanguage, 0)
        Shared.writeResult(Shared.DictationResult(
            id: id, text: insert, spoken: spoken, language: latestLanguage,
            at: Date().timeIntervalSince1970, publishedUptime: now))
        purpose = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { publish(.idle) }
    }

    private static func join(_ existing: String, _ piece: String) -> String {
        let addition = Shared.dictatedInsert(before: existing, text: piece)
        return addition.isEmpty ? existing : existing + addition
    }

    private func setPaused(_ on: Bool) {
        paused = on
        Shared.defaults.set(on, forKey: Shared.Key.paused)
    }

    private func dropStream() {
        stream?.cancel()
        stream = nil
    }

    // MARK: Helpers

    private func ensureMicrophone() async -> Bool {
        if await recorder.requestPermission() { return true }
        fail("Operator needs the microphone: Settings → Operator → Microphone.")
        return false
    }

    private func fail(_ message: String) {
        errorID = UUID()
        lastError = message
        purpose = nil
        footerLive = false
        Shared.defaults.set(message, forKey: Shared.Key.error)
        // Stays until the next dictation, so the keyboard cannot miss it.
        publish(.error)
    }

    private func publish(_ new: DictationState) {
        state = new
        if new != .error { lastError = nil }
        if new == .idle || new == .error {
            notes.finishDraft()
            captureEnding = false
            captureSent = false
            if new == .idle { footerLive = false }
        }
        Shared.defaults.set(new.rawValue, forKey: Shared.Key.state)
        if new != .recording {
            Shared.defaults.set(0, forKey: Shared.Key.level)
            ticker?.invalidate()
            ticker = nil
        }
        if new != .recording, new != .transcribing { elapsed = 0 }
        Shared.commit()  // Publish the result before notifying the keyboard.
        Signal.changed.post()
        // ActivityKit updates on its own turn, so it does not run inside the footer spring.
        let recording = new == .recording
        let paused = paused
        let elapsed = recorder.capturedSeconds
        Task { @MainActor in
            RecordingLive.sync(recording: recording, paused: paused, elapsed: elapsed)
        }
    }
}

/// Per-step timing of each dictation (2026-11-11). `diagnostics.lastDictation` is the running one,
/// `diagnostics.recentDictations` the last 20 (oldest first), both in the app's standard defaults.
/// The keyboard's insertion (`diagnostics.lastInsertion` in the App Group, with the result's id) is
/// merged into its dictation's entry when it shows: after the archive and at the next start.
enum DictationLog {
    static let lastKey = "diagnostics.lastDictation"
    static let recentKey = "diagnostics.recentDictations"
    static let limit = 20
    private static let queue = DispatchQueue(label: "com.nckrtl.operator.dictation-log", qos: .utility)

    /// Merges `changes` into the running dictation's entry (NSNull removes a key).
    static func update(_ changes: [String: Any]) {
        var note = UserDefaults.standard.dictionary(forKey: lastKey) ?? [:]
        for (key, value) in changes { note[key] = value is NSNull ? nil : value }
        UserDefaults.standard.set(note, forKey: lastKey)
    }

    /// Adds the running dictation's entry to the recent list (replacing an entry with its id),
    /// off the main thread, then merges the keyboard's insertion once it had time to land.
    static func archive() {
        guard let note = UserDefaults.standard.dictionary(forKey: lastKey) else { return }
        queue.async {
            var recent = UserDefaults.standard.array(forKey: recentKey) as? [[String: Any]] ?? []
            if let id = note["id"] as? String, let index = recent.firstIndex(where: { $0["id"] as? String == id }) {
                recent[index] = note
            } else {
                recent.append(note)
            }
            UserDefaults.standard.set(Array(recent.suffix(limit)), forKey: recentKey)
            merge()
        }
        queue.asyncAfter(deadline: .now() + 1.5) { merge() }
    }

    static func mergeInsertion() { queue.async { merge() } }

    /// The keyboard's last insertion into the entry with its result id: publication → insertion
    /// request and the proxy call.
    private static func merge() {
        Shared.commit()
        guard let insertion = Shared.defaults.dictionary(forKey: "diagnostics.lastInsertion"),
              let resultID = insertion["resultID"] as? String else { return }
        var recent = UserDefaults.standard.array(forKey: recentKey) as? [[String: Any]] ?? []
        guard let index = recent.lastIndex(where: { $0["resultID"] as? String == resultID }),
              recent[index]["publicationToInsertionRequestMs"] == nil else { return }
        for key in ["publicationToInsertionRequestMs", "proxyCallMs"] { recent[index][key] = insertion[key] }
        if let published = recent[index]["stopToPublicationMs"] as? Double,
           let toInsert = insertion["publicationToInsertionRequestMs"] as? Double {
            recent[index]["stopToInsertionRequestMs"] = published + toInsert
            if let tap = recent[index]["tapToStopMs"] as? Double { recent[index]["tapToInsertionRequestMs"] = tap + published + toInsert }
        }
        UserDefaults.standard.set(recent, forKey: recentKey)
        if var last = UserDefaults.standard.dictionary(forKey: lastKey), last["resultID"] as? String == resultID {
            for key in ["publicationToInsertionRequestMs", "proxyCallMs", "stopToInsertionRequestMs", "tapToInsertionRequestMs"] {
                if let value = recent[index][key] { last[key] = value }
            }
            UserDefaults.standard.set(last, forKey: lastKey)
        }
    }
}

/// The last 50 microphone and dictation problems, with the time, in the app's standard defaults
/// (`diagnostics.log`; read it with `devicectl device copy from`, ios/AGENTS.md). Only problems are
/// noted, so the log shows what went wrong around a failed dictation.
enum Diagnostics {
    static let key = "diagnostics.log"

    static func note(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        var lines = UserDefaults.standard.stringArray(forKey: key) ?? []
        lines.append("\(stamp) \(line)")
        UserDefaults.standard.set(Array(lines.suffix(50)), forKey: key)
    }
}
