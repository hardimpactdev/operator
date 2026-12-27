import Foundation

extension DictationCoordinator {
    /// One helper event (React's `worker` listener, plus what Rust did before it: the overlay's
    /// `feedback`/`level`/`streamText`, the ⌘V handshake on `pasteKey` and Return on `submitKey`).
    public func handle(_ event: HelperEvent) {
        // Meter levels arrive every 20 ms while recording and only move the bars: they change no
        // status, activation or quit state, so they skip the snapshot comparison.
        if event.kind == .level {
            if event.engine == .native { apply(overlayMachine.level(event.level ?? 0, bands: event.bands ?? [])) }
            return
        }
        handleEvent(event)
        stateChanged()
    }

    private func handleEvent(_ event: HelperEvent) {
        // Stage events precede the result, and carry the recording's stable identity. Commands
        // and late events from cancelled jobs never become review/training records.
        if event.type == "reviewStage", let id = event.requestId,
           let job = pending?.id == id ? pending : finishingJob(id), !job.navigate, !job.calibrate,
           let evidence = event["evidence"] {
            runs.recordEvidence(evidence, forRun: id)
            return
        }
        if event.type == "audioArchive", let id = event.requestId {
            runs.recordEvidence(["stage": "audioArchive", "kind": "storage", "status": event["status"] ?? "unavailable",
                                 "reason": event.message.map(HelperJSON.string) ?? .null], forRun: id)
            if event["status"]?.string == "failed" {
                runs.recordingSaveFailed("Recording could not be saved: " + (event.message ?? "Disk write failed"))
            }
            return
        }
        switch event.kind {
        // The overlay (Rust overlay.rs). Levels are handled in `handle` and never get here.
        case .level:
            return
        case .feedback:
            if event.engine == .native { overlayFeedback(event.state ?? "hidden") }
        case .streamText:
            guard let job = pending, event.requestId == job.id, status == .recording else { return }
            let text = job.formatted(event.text ?? "")
            apply(overlayMachine.streamText(text))
            if !text.isEmpty { liveText = text }

        // The paste handshake (Rust main.rs): ⌘V from the trusted main app, then the result to
        // operator-native and `pasted` (or an error) to the coordinator.
        case .pasteKey:
            let requestId = event.requestId
            var failure: String?
            do { try keys.sendPaste() } catch { failure = (error as? LocalizedError)?.errorDescription ?? "\(error)" }
            // Keep the transcript on the clipboard when dispatch fails; only a success permits restoring it.
            send(.pasteResult(.init(requestId: requestId ?? "", dispatched: failure == nil)))
            var fields: [String: HelperJSON] = requestId.map { ["requestId": .string($0)] } ?? [:]
            if let failure {
                fields["message"] = .string("\(failure) Transcript copied to your clipboard.")
                handleEvent(HelperEvent("error", engine: .native, fields))
            } else {
                handleEvent(HelperEvent("pasted", engine: .native, fields))
            }
        case .submitKey:
            // The pasted dictation is in the field: press Return (finished with Return).
            try? keys.sendReturn()

        case .audioPause: audioPause(event)
        case .screenContextReady:
            if let job = pending, event.requestId == job.id, status == .recording {
                prepareCleanup(job, context: event.context ?? "")
                // The stop will carry this context: prepare for that request.
                prepareTail(job, context: event.context ?? "", contextSource: event.contextSource)
            }
        case .pauseReady: pauseReady(event)
        case .cleanupProgress, .cleanupLoaded, .cleanupError: cleanupEvent(event)
        case .permissions:
            permissions.microphone = event["microphone"]?.bool == true
            permissions.screenCapture = event["screenCapture"]?.bool == true
        case .online:
            if event.engine == .native { send(.prepareMicrophone(.init(microphone: settings.microphone))) }
        case .microphones:
            microphones = event["devices"]?.array?.compactMap { device in
                guard let uid = device["uid"]?.string, let name = device["name"]?.string else { return nil }
                return DictationMicrophone(uid: uid, name: name, bluetooth: device["bluetooth"]?.bool == true)
            } ?? []
            defaultMicrophone = event["defaultUid"]?.string ?? ""
        case .recording: recording(event)
        case .audio:
            guard let samples = event.samples else { return }
            let audio = RecordedAudio(samples: samples, context: event.context, contextSource: event.contextSource, speechEnd: event.speechEnd)
            if let job = finishingJob(event.requestId) {
                job.audio = audio
                beginReview(job)
                if job.remote != nil { stopOpenAI(job, audio); return }
                runSession(job, audio)
                return
            }
            guard let job = pending, event.requestId == nil || event.requestId == job.id else {
                releaseAudio(event.requestId)
                return
            }
            job.audio = audio
            beginReview(job)
            if job.remote != nil {
                job.paste = event.recorded && job.paste
                if job.session != nil { detach(job) }
                stopOpenAI(job, audio)
                return
            }
            if job.session != nil {
                detach(job)
                runSession(job, audio)
                return
            }
            run(audio, paste: event.recorded && job.paste)
        case .loaded: modelLoaded(event)
        case .serverTest:
            if let id = event.requestId, id == serverTest?.requestId, serverTest?.result == nil {
                let fields: HelperJSON = .object([
                    "address": event["address"] ?? .null, "token": event["token"] ?? .null,
                    "gpu": event["gpu"] ?? .null, "error": event["error"] ?? .null,
                    "phase": event["phase"] ?? .null,
                ])
                serverTest?.progress = fields
                if event["done"]?.bool == true { serverTest?.result = fields }
            }
        case .serverStatus:
            serverStatus = ServerConnectionStatus(state: event.state ?? "off", name: event["name"]?.string, address: event["address"]?.string,
                                                  latency: event["latency"]?.double, error: event.error)
        case .progress:
            // Download progress carries a percentage; the status card's bar fills with it.
            let progress = event.percent.map { $0 / 100 }
            if !status.isCapturing { message = event.message ?? "Working…" }
            downloadProgress = progress
        case .result: result(event)
        case .error: failure(event)
        case .cancelled:
            if let job = finishingJob(event.requestId) { endSession(job, .cancelled); return }
            if let id = event.requestId, id != pending?.id { return }
            endPendingSession(.cancelled)
            finishWaiters(.failed(409, "Dictation cancelled"))
            pending = nil
            status = loaded == selected ? .ready : modelLoading ? .loading : .idle
            message = "Ready when you are."
        case .copied:
            message = "Copied to clipboard."
        case .pasted, .pasteSkipped: pasted(event)
        case .pasteFailed:
            // ⌘V reached the app but its focused text did not change (the paste check): the
            // transcript stayed on the clipboard.
            guard let id = event.requestId else { return }
            runs.setDelivery(.notPasted, forRun: id)
            if status == .ready { message = event.message ?? "Not pasted. Transcript copied to your clipboard." }
        case .observedCorrection: observedCorrection(event)
        case .exited:
            // Rust hid the overlay with an error whenever a helper stopped.
            overlayFeedback("error")
            if event.engine == .speech { speechExited(event) } else { nativeExited() }
        case .restarted:
            if workerFailed?.engine == event.engine { workerFailed = nil; error = "" }
            if event.engine == .speech, loaded != selected, !modelLoading { load() }
        case .workerFailed:
            let text = event.message ?? "A helper keeps stopping."
            workerFailed = WorkerFailure(engine: event.engine, message: text)
            error = text
            if status == .loading { status = .idle }
        // Diagnostics and events nobody waits for: no change, no re-render.
        case .log, .cleanupUnloaded, .cleanupPrepared, .unloaded, .submitted, .navigationPositioned, .unknown:
            return
        }
    }

    // MARK: Recording events

    private func recording(_ event: HelperEvent) {
        if let job = finishingJob(event.requestId) {
            adopt(job, event)
            beginReview(job)
            return
        }
        // operator-native handles commands in order: a session ended while arming that has not
        // reported its recording by now never started.
        for job in finishing where job.recordingAt == nil && job.audio == nil && event.requestId != nil { endSession(job, .complete("")) }
        guard let job = pending else {
            send(.cancel(.init(reason: "no dictation waits for it")))
            return
        }
        if let id = event.requestId, id != job.id { return }
        adopt(job, event)
        beginReview(job)
        prepareCleanup(job, context: "")
        status = .recording
        message = "Listening. Take your time."
        liveText = ""
        lastNavigationContext = event.navigationContext
        if let device = event["inputDevice"], let name = device["name"]?.string {
            lastInputDevice = DictationInputDevice(name: name, bluetooth: device["bluetooth"]?.bool == true, fellBack: device["fellBack"]?.bool == true)
        }
        if !stopAfterArm { prepareTail(job, context: "", contextSource: nil) }
        if stopAfterArm {
            stopAfterArm = false
            stopRecording()
        }
    }

    private func adopt(_ job: Job, _ event: HelperEvent) {
        if job.remote != nil && job.recordingAt != nil { return }
        job.navigationContext = event.navigationContext
        if job.recordingAt == nil { job.recordingAt = clock.now }
        if let appId = DictationRules.recordingPlace(event.navigationContext, product: product).appId, job.snapshot.dictionaryEnabled {
            job.dictionary = words.recordingWords(appId: appId)
        }
        job.decision = DictationRules.decisionApp(event.navigationContext, settings: job.snapshot, product: product, words: words)
        job.details = words.wordDetails(job.dictionary)
        if job.remote != nil { startOpenAI(job) }
        else { prepareSpeech(job) }
    }

    /// Optional work must never cancel capture when dispatch fails. One request at a time; later
    /// pauses can include all audio not yet prepared.
    private func audioPause(_ event: HelperEvent) {
        if let job = pending, let remote = job.remote, event.requestId == job.id {
            // Short sentence gaps are speculative local decoding hints, not safe cuts.
            if job.snapshot.openAIMode == .standard, job.fallback == nil, !event.sentenceCut,
               let cut = event.cutSample, status == .recording {
                remote.pause(at: cut)
            }
            return
        }
        guard let job = pending, job.pauseTranscription, !job.pauseFailed, !job.navigate, event.requestId == job.id,
              status == .recording, loaded != nil, loaded == selected else { return }
        if pauseInFlight != nil {
            // The newest hint waits for the one in flight; a sentence gap never replaces a waiting
            // Silero pause.
            if pauseInFlight == job.id && !(pauseWaiting.map { !$0.sentenceCut } == true && event.sentenceCut) { pauseWaiting = event }
            return
        }
        sendPause(job, event)
    }

    private func pauseReady(_ event: HelperEvent) {
        if pauseInFlight == event.requestId { pauseInFlight = nil }
        let job = pending
        if let job, job.id == event.requestId {
            if event.message != nil { job.pauseFailed = true }
            pausePreparedSeconds = event.message != nil ? 0 : event.preparedSeconds ?? 0
        }
        let waiting = pauseWaiting
        pauseWaiting = nil
        if let waiting, let job, job.id == waiting.requestId, !job.pauseFailed, pauseInFlight == nil,
           status == .recording, loaded == selected { sendPause(job, waiting) }
    }

    private func cleanupEvent(_ event: HelperEvent) {
        // Only the model the setting asks for; a late event from an earlier choice is ignored.
        guard let model = event.model, model == settings.postProcessing, event.requestId == cleanupLoadID else { return }
        switch event.kind {
        case .cleanupLoaded: cleanupState = CleanupModelState(model: model, state: .ready)
        case .cleanupError: cleanupState = CleanupModelState(model: model, state: .error, message: event.message)
        default: cleanupState = CleanupModelState(model: model, state: event.percent != nil ? .downloading : .loading, percent: event.percent, message: event.message)
        }
    }

    private func modelLoaded(_ event: HelperEvent) {
        guard event.model == selected else { return }
        modelLoading = false
        // A changed language selection must finish loading its own model set before queued audio.
        if event.detector.map({ $0 != settings.languageDetector }) == true
            || event.fields["voiceCommands"]?.bool.map({ $0 != settings.voiceCommands }) == true {
            load(reloadCleanup: false)
            return
        }
        let idle = status.isArmable
        loaded = event.model
        downloadProgress = nil
        if idle {
            status = .ready
            message = "Model loaded. Ready when you are."
            error = ""
        }
        if let audio = waitingAudio, let job = pending { run(audio, paste: job.paste) }
        // A speech worker that loaded during the recording (the first load, or a restart) knows
        // nothing of it: its language route first (a tail pass never decides one), then the stop
        // request to prepare for.
        if status == .recording, let job = pending, job.remote == nil, job.recordingAt != nil {
            prepareSpeech(job)
            job.tailRequest = nil
            prepareTail(job, context: job.tailContext.text, contextSource: job.tailContext.source)
        }
        for job in finishing where job.queued {
            job.queued = false
            if let audio = job.audio { transcribe(job, audio) }
        }
    }

    func beginReview(_ job: Job) {
        guard !job.navigate, !job.calibrate, !job.resultHandled else { return }
        let place = DictationRules.recordingPlace(job.navigationContext, product: product)
        var record = DictationRunRecord(id: job.id, mode: .dictation, model: selected, text: "",
            seconds: 0, duration: job.audio.map { Double($0.samples) / 16000 } ?? 0, language: job.language,
            created: DictationRules.isoString(job.recordingAt ?? clock.now), appId: place.appId, appName: place.appName)
        record.review = ["reviewVersion": 1, "sessionID": .string(job.id),
                         "callerSession": job.session.map(HelperJSON.string) ?? .null,
                         "recognitionSource": "unavailable: no final result",
                         "sampleCount": job.audio.map { .number(Double($0.samples)) } ?? .null]
        runs.beginReview(record)
    }

    // MARK: Results

    private func result(_ event: HelperEvent) {
        guard let job = pending?.id == event.requestId ? pending : finishingJob(event.requestId), !job.resultHandled else { return }
        job.resultHandled = true
        closeOpenAI(job)
        releaseAudio(job.id)
        if job.calibrate {
            calibrationResult(event.text ?? "")
            return
        }
        let text = job.formatted(event.text ?? "")
        let place = DictationRules.recordingPlace(job.navigationContext, product: product)
        let language = event.language.flatMap { $0.isEmpty ? nil : $0 } ?? job.language
        let termFix = event.termFix?.array.flatMap { fixes -> HelperJSON? in
            let kept = fixes.compactMap { fix -> HelperJSON? in
                guard let heard = fix["heard"]?.string, let term = fix["term"]?.string else { return nil }
                return ["heard": .string(heard), "term": .string(term)]
            }
            return kept.isEmpty ? nil : .array(kept)
        }
        var run = DictationRunRecord(
            id: job.id, mode: job.navigate ? .routine : .dictation, model: job.openAITranscript == nil ? event.model ?? selected : job.snapshot.openAIMode.model, text: text,
            seconds: event.seconds ?? 0, duration: event.duration ?? 0, language: language,
            created: DictationRules.isoString(clock.now), cleanup: DictationRules.runCleanup(event.cleanup), termFix: termFix,
            route: event.route, server: event.server, appId: place.appId, appName: place.appName, place: place.place,
            delivery: job.paste ? nil : .copied)
        if job.remote != nil {
            var provider: [String: HelperJSON] = ["name": .string(RemoteProvider.openAI.name), "provider": "openAI"]
            if let reason = job.fallback { provider["fallback"] = .string(reason.message) }
            run.server = .object(provider)
        }
        if !job.navigate && !job.calibrate {
            var reviewFields: [String: HelperJSON] = [
                "reviewVersion": 1, "sessionID": .string(job.id),
                "appRevision": (Bundle.main.object(forInfoDictionaryKey: "OperatorCommit") as? String).map(HelperJSON.string) ?? .null,
                "callerSession": job.session.map(HelperJSON.string) ?? .null,
                "workerFinal": .string(event.text ?? ""),
                "recognition": event["recognition"] ?? .null,
                "recognitionSource": event["recognitionSource"] ?? .string("unavailable"),
                "abbreviateUnits": .bool(job.abbreviateUnits), "spokenPunctuation": .bool(job.spokenPunctuation), "cleanupEnabled": .bool(job.cleanupEnabled),
                "cancelledToHistory": .bool(job.keptCancelled),
                "sampleCount": job.audio.map { .number(Double($0.samples)) } ?? .null,
            ]
            reviewFields["workerRequestSeconds"] = event["seconds"] ?? .null
            reviewFields["workerStopSeconds"] = event["workerStopSeconds"] ?? .null
            run.review = .object(reviewFields)
            runs.recordEvidence(.object([
                "id": .string(UUID().uuidString), "stage": "unitSymbols", "kind": "deterministic",
                "status": .string(job.abbreviateUnits || job.spokenPunctuation ? "completed" : "skipped"),
                "input": .string(event.text ?? ""), "output": .string(text),
            ]), forRun: job.id)
        }
        let spoken = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if spoken || run.review != nil {
            runs.save(run)
        }
        if !job.navigate, job.remote == nil, spoken, job.uploadAllowed,
           job.snapshot.server == settings.server, settings.server.uploadsTranscripts {
            uploader?.upload(run, platform: settings.server.platform)
        }
        let counters = ["cleaned": \CleanupCounts.cleaned, "kept": \.keptOriginal, "timeout": \.timedOut, "unchanged": \.unchanged]
        if let status = event.cleanup?["status"]?.string, let counter = counters[status] { cleanupCounts[keyPath: counter] += 1 }
        let alternatives = DictationRules.alternativeCounts(event.cleanup)
        if alternatives.offered { cleanupCounts.alternativesOffered += 1 }
        if alternatives.applied { cleanupCounts.alternativesApplied += 1 }
        if !job.navigate {
            lastScreenContext = event.screenContext
            lastPauseTranscription = event.pauseTranscription
        }
        lastRoute = event.route
        if job.session != nil {
            if pending === job { detach(job) }
            endSession(job, .complete(text))
            return
        }
        status = job.paste && !text.isEmpty ? .transcribing : .ready
        message = text.isEmpty ? "No speech detected." : job.keptCancelled ? "Cancelled: the transcript is in the history, not pasted." : "Transcription complete."

        if text.isEmpty, job.profanityFilter, event.cleanup?["original"]?.string?.isEmpty == false { message = "Nothing left after filtering." }

        if job.navigate, spoken, let router = commandRouter {
            routeCommand(job, run: run, prints: event.prints, router: router)
            return
        }
        deliver(job, text: text, language: language)
    }

    /// A command recording: the router decides; anything it does not run is dictation.
    private func routeCommand(_ job: Job, run: DictationRunRecord, prints: HelperJSON?, router: CommandRouter) {
        activeCommand = true
        send(.feedback(.init(state: .transcribing)))
        status = .transcribing
        message = "Checking voice command…"
        let command = CommandTranscript(requestId: job.id, text: run.text, model: run.model, seconds: run.seconds, duration: run.duration,
                                        navigationContext: job.navigationContext, prints: prints)
        Task { @MainActor [weak self] in
            let outcome = await router.route(command) { [weak self] in self?.pending !== job }
            guard let self, self.pending === job else { return }
            switch outcome {
            case .executed(let message):
                self.pending = nil
                self.activeCommand = false
                if self.recordingSession { self.recordingSession = false; self.send(.feedback(.init(state: .complete))) }
                self.status = .ready
                self.message = message
                self.lastNavigation = message
                self.finishWaiters(.failed(409, message))
            case .dictation(let note):
                self.activeCommand = false
                self.lastNavigation = note
                self.status = job.paste ? .transcribing : .ready
                self.deliver(job, text: run.text, language: run.language)
            }
            self.stateChanged()
        }
    }

    /// Paste (with Return when finished with Return), or answer the completion waiters.
    private func deliver(_ job: Job, text: String, language: String? = nil) {
        // Keep a command's fallback paste cancellable until operator-native acknowledges dispatch.
        let commandPaste = job.navigate && job.paste && !text.isEmpty
        if !commandPaste { pending = nil }
        if recordingSession && !commandPaste {
            recordingSession = false
            send(.feedback(.init(state: .complete)))
        }
        if job.paste && !text.isEmpty {
            pastePending = job.id
            let pasteLang = language.flatMap { ($0.isEmpty || $0 == "auto") ? nil : $0 }
            let protectedWords = job.dictionary.isEmpty ? nil : job.dictionary
            let watch = settings.watchesCorrections
            // The run was saved under the job's ID.
            watchedPaste = watch ? (requestId: job.id, runId: job.id) : nil
            if !send(.paste(.init(text: text, requestId: job.id, submit: job.submit ? true : nil,
                                  language: pasteLang, protectedWords: protectedWords, watchCorrections: watch ? true : nil))) {
                pastePending = nil
                watchedPaste = nil
                finishWaiters(.failed(500, "Could not send paste"))
            }
        } else {
            finishWaiters(.failed(422, text.isEmpty ? "No speech detected" : "Paste was not requested"))
        }
    }

    /// The user fixed a word of the last paste. An event for another paste, or one that arrives after
    /// the setting was turned off, is dropped; the archive refuses a missing or deleted run.
    private func observedCorrection(_ event: HelperEvent) {
        guard event.engine == .native, settings.watchesCorrections, let watched = watchedPaste, event.requestId == watched.requestId,
              let pasted = event["pasted"]?.string, let edited = event["edited"]?.string, !pasted.isEmpty, !edited.isEmpty else { return }
        watchedPaste = nil
        let app = event["appId"]?.string.flatMap { id in
            id.isEmpty ? nil : AppRef(id: id, name: event["appName"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? id)
        }
        let runs = runs
        // Optional evidence: a failed write must not disturb dictation.
        Task { _ = try? await runs.recordObservedEdit(runId: watched.runId, pasted: pasted, edited: edited, app: app) }
    }

    private func failure(_ event: HelperEvent) {
        if event.engine == .speech, let id = event.requestId,
           let job = pending?.id == id ? pending : finishingJob(id), let text = job.openAITranscript, !job.resultHandled {
            // Recognition succeeded. Optional cleanup failure must not lose the paid result.
            deliverOpenAIText(job, text: text)
            return
        }
        let text = event.message ?? (event.engine == .speech ? "The speech engine returned an error." : "The engine returned an error.")
        if let job = finishingJob(event.requestId) {
            releaseAudio(job.id)
            endSession(job, .failed(text))
            return
        }
        if let id = event.requestId, id != pending?.id, id != pastePending { return }
        if event.engine == .speech { modelLoading = false }
        // A failed load fails the sessions whose audio waits for it.
        if event.engine == .speech, event.requestId == nil {
            for job in finishing where job.queued { releaseAudio(job.id); endSession(job, .failed(text)) }
        }
        // A speech worker error that names no recording (a failed load) does not end the one in
        // progress: operator-native keeps its audio, and the stop loads the model again (run).
        if event.engine == .speech, event.requestId == nil, pending != nil, status.isCapturing || (pending?.remote != nil && pending?.processingFinal == false) {
            error = event.message ?? "The speech engine returned an error."
            return
        }
        let current = status
        if current.isCapturing { send(.cancel(.init(reason: String("error: \(event.message ?? "")".prefix(200))))) }
        pastePending = nil
        finishWaiters(.failed(500, event.message ?? "Dictation failed"))
        if recordingSession {
            recordingSession = false
            send(.feedback(.init(state: .error)))
        }
        waitingAudio = nil
        if let job = pending, !current.isCapturing { releaseAudio(job.id) }
        endPendingSession(.failed(text))
        pending = nil
        downloadProgress = nil
        status = loaded == selected ? .ready : modelLoading ? .loading : .idle
        error = text
    }

    private func pasted(_ event: HelperEvent) {
        guard let id = event.requestId, id == pastePending else { return }
        pastePending = nil
        if let job = pending, job.id == id, job.navigate {
            pending = nil
            activeCommand = false
            recordingSession = false
            send(.feedback(.init(state: .complete)))
        }
        let landed = event.kind == .pasted
        runs.setDelivery(landed ? .pasted : .notPasted, forRun: id)
        status = .ready
        message = landed ? "Paste shortcut sent to your active app." : event.message ?? "Paste skipped."
        finishWaiters(landed ? .init(code: 200, status: "complete", transcribed: true, pasted: true)
                             : .init(code: 409, error: event.message ?? "Paste skipped", transcribed: true, pasted: false))
    }

    // MARK: Helper exits

    private func speechExited(_ event: HelperEvent) {
        // Never repeat paid recognition or retry a failed local fallback. If only
        // cleanup was interrupted, the matching final transcript is still usable.
        for job in finishing + [pending].compactMap({ $0 }) where job.remote != nil && job.processingFinal && !job.resultHandled {
            failure(HelperEvent("error", engine: .speech, [
                "requestId": .string(job.id), "message": "Local transcription stopped. Check the recording in Transcriptions."
            ]))
        }
        // operator-native replays every recording it keeps; finishing sessions transcribe again once loaded.
        for job in finishing where !job.resultHandled {
            if job.remote != nil && !job.processingFinal { continue }
            if job.restarts < DictationRules.maxSpeechRestarts {
                job.restarts += 1
                if job.audio != nil { job.queued = true }
            } else {
                releaseAudio(job.id)
                endSession(job, .failed("Speech worker stopped"))
            }
        }
        if let job = pending, !job.resultHandled, job.restarts < DictationRules.maxSpeechRestarts,
           status.isCapturing || status == .transcribing {
            // operator-native still holds the recording: the supervisor restarts the worker (and has
            // operator-native replay the audio); send the transcription again once the model is loaded.
            job.restarts += 1
            modelLoading = false
            pauseInFlight = nil
            pauseWaiting = nil
            if status == .transcribing, job.remote == nil || job.processingFinal, let audio = job.audio, waitingAudio == nil { waitingAudio = audio }
            cleanupState = nil
            load()
            return
        }
        // Too many stops during the same recording, or one with nothing in flight.
        let current = status
        let lost = pending != nil && (current.isCapturing || current == .transcribing)
        modelLoading = false
        if let job = pending, !current.isCapturing { releaseAudio(job.id) }
        endPendingSession(.failed("Speech worker stopped"))
        pending = nil
        if current.isCapturing { send(.cancel(.init(reason: "the speech engine kept stopping"))) }
        finishWaiters(.failed(500, "Speech worker stopped"))
        waitingAudio = nil
        if recordingSession {
            recordingSession = false
            send(.feedback(.init(state: .error)))
        }
        // The supervisor restarts it; `restarted` reloads the model.
        let restarting = event.restarting != false
        status = restarting ? .loading : .idle
        loaded = nil
        downloadProgress = nil
        cleanupState = nil
        if restarting { message = "Restarting the speech engine…" }
        error = lost ? "The speech engine kept stopping during this recording, so the recording was lost." : ""
    }

    private func nativeExited() {
        for job in finishing where job.audio == nil { endSession(job, .failed("The audio helper stopped; the recording was lost")) }
        // A recording operator-native had not handed over yet is gone. A transcription already sent finishes.
        if let job = pending, job.audio == nil, waitingAudio == nil, !job.resultHandled,
           status.isCapturing || status == .transcribing {
            if job.pauseTranscription || job.postProcessing != nil { trySend(.discardPauses(.init(requestId: job.id))) }
            endPendingSession(.failed("The audio helper stopped; the recording was lost"))
            pending = nil
            waitingAudio = nil
            stopAfterArm = false
            recordingSession = false
            finishWaiters(.failed(500, "The audio helper stopped; the recording was lost"))
            status = loaded == selected ? .ready : modelLoading ? .loading : .idle
            error = "The audio helper stopped, so this recording was lost. It restarts by itself."
        }
        // A paste the helper was preparing never completes.
        if let paste = pastePending {
            if pending?.id == paste { pending = nil; activeCommand = false }
            pastePending = nil
            recordingSession = false
            finishWaiters(.failed(500, "The audio helper stopped before pasting"))
            status = loaded == selected ? .ready : .idle
            message = "Not pasted. Copy the transcript from the list."
        }
    }
}
