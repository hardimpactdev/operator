import Foundation

/// A caller session's state (`/dictate/start {"session"}`), kept a few minutes after it ends.
struct CallerSession {
    enum Outcome: Equatable {
        case complete(String)
        case cancelled
        case failed(String)
    }
    var jobID: String
    var outcome: Outcome?
    var ended: Date?
}

/// Caller sessions: Local API recordings that a caller owns by ID. They never paste or touch the
/// clipboard. One records at a time; once its recording ends it finishes in the background, so a
/// new recording can start while earlier sessions transcribe.
extension DictationCoordinator {
    /// `/dictate/start {"session"}`: ends a session that records or arms (it keeps transcribing),
    /// then records this one.
    public func startSession(_ session: String) -> DictationControlResult {
        defer { stateChanged() }
        guard !isQuitting else { return .failed(503, "Operator is quitting") }
        pruneSessions()
        if let job = pending, job.session == session { return .init(code: 200, action: "unchanged", status: status.rawValue, session: session) }
        if sessions[session] != nil { return .init(code: 409, status: status.rawValue, error: "Session \(session) was already used", session: session) }
        if let job = pending {
            guard job.session != nil, status.isCapturing else {
                return .init(code: 409, status: status.rawValue, error: "\(ProductIdentity.localAPIProductName) is busy", session: session)
            }
            if status == .arming {
                // operator-native starts the recording before it reads this stop.
                send(.stop)
                detach(job)
            } else {
                stopRecording()
            }
        }
        guard status.isArmable else { return .init(code: 409, status: status.rawValue, error: "\(ProductIdentity.localAPIProductName) is busy", session: session) }
        start(session: session)
        guard let job = pending, job.session == session else {
            return .init(code: 500, status: status.rawValue, error: error.isEmpty ? "Could not start recording" : error, session: session)
        }
        sessions[session] = CallerSession(jobID: job.id)
        return .init(code: 202, action: "start", status: status.rawValue, session: session)
    }

    /// `/dictate/stop {"session"}`: stops the session if it records, and answers with its final
    /// transcript (200), 404 unknown, 409 cancelled, 500 failed, or 504 after 119 s.
    public func stopSession(_ session: String, _ reply: @escaping (DictationControlResult) -> Void) {
        answerSession(session, stopping: true, reply)
    }

    public func stopSession(_ session: String) async -> DictationControlResult {
        await withCheckedContinuation { continuation in stopSession(session) { continuation.resume(returning: $0) } }
    }

    /// `/dictate/wait {"session"}`: answers as a stop does, but never stops the recording. The
    /// caller learns when the session ends some other way: the shortcut, or the next session's start.
    public func waitSession(_ session: String, _ reply: @escaping (DictationControlResult) -> Void) {
        answerSession(session, stopping: false, reply)
    }

    public func waitSession(_ session: String) async -> DictationControlResult {
        await withCheckedContinuation { continuation in waitSession(session) { continuation.resume(returning: $0) } }
    }

    private func answerSession(_ session: String, stopping: Bool, _ reply: @escaping (DictationControlResult) -> Void) {
        defer { stateChanged() }
        pruneSessions()
        guard let entry = sessions[session] else { reply(.init(code: 404, error: "Unknown session", session: session)); return }
        if let outcome = entry.outcome { reply(Self.result(outcome, session: session)); return }
        nextWaiter += 1
        let id = nextWaiter
        let timer = clock.schedule(after: DictationRules.completionTimeout) { [weak self] in
            guard let self, let waiting = self.sessionWaiters.removeValue(forKey: id) else { return }
            waiting.waiter.reply(.init(code: 504, error: "Timed out waiting for the transcript", session: session))
        }
        sessionWaiters[id] = (session, Waiter(timer: timer, reply: reply))
        if stopping, let job = pending, job.id == entry.jobID { stopRecording() }
    }

    /// `/dictate/cancel {"session"}`: cancels only that session.
    public func cancelSession(_ session: String) -> DictationControlResult {
        defer { stateChanged() }
        pruneSessions()
        guard let entry = sessions[session] else { return .init(code: 404, error: "Unknown session", session: session) }
        if entry.outcome != nil { return .init(code: 200, action: "unchanged", status: status.rawValue, session: session) }
        if let job = pending, job.id == entry.jobID {
            cancel(reason: "api")
        } else if let job = finishingJob(entry.jobID) {
            if job.pauseTranscription || job.postProcessing != nil { trySend(.discardPauses(.init(requestId: job.id))) }
            releaseAudio(job.id)
            endSession(job, .cancelled)
        }
        return .init(code: 202, action: "cancel", status: status.rawValue, session: session)
    }

    // MARK: Internals

    func finishingJob(_ requestId: String?) -> Job? {
        guard let requestId else { return nil }
        return finishing.first { $0.id == requestId }
    }

    /// The session's recording ended: it finishes in the background and the next one may start.
    func detach(_ job: Job) {
        guard pending === job else { return }
        pending = nil
        finishing.append(job)
        stopAfterArm = false
        pauseInFlight = nil
        pauseWaiting = nil
        liveText = ""
        if recordingSession {
            recordingSession = false
            send(.feedback(.init(state: .complete)))
        }
        status = loaded == selected ? .ready : modelLoading ? .loading : .idle
        message = "Ready when you are."
    }

    /// The transcription of a finishing session: now when the model is loaded, else once it is.
    func runSession(_ job: Job, _ audio: RecordedAudio) {
        job.audio = audio
        guard loaded == selected else {
            job.queued = true
            if !modelLoading { load() }
            return
        }
        job.queued = false
        transcribe(job, audio)
    }

    /// Ends the session (pending or finishing) and answers its waiters.
    func endSession(_ job: Job, _ outcome: CallerSession.Outcome) {
        closeOpenAI(job)
        if !job.navigate, !job.calibrate, !job.resultHandled {
            if outcome == .cancelled { runs.discardReview(forRun: job.id) }
            if case .failed(let reason) = outcome { runs.interruptReview(forRun: job.id, reason: reason) }
        }
        finishing.removeAll { $0 === job }
        guard let session = job.session, sessions[session]?.jobID == job.id, sessions[session]?.outcome == nil else { return }
        sessions[session]?.outcome = outcome
        sessions[session]?.ended = clock.now
        let result = Self.result(outcome, session: session)
        for (id, waiting) in sessionWaiters.sorted(by: { $0.key < $1.key }) where waiting.session == session {
            sessionWaiters.removeValue(forKey: id)
            waiting.waiter.timer.cancel()
            waiting.waiter.reply(result)
        }
        pruneSessions()
    }

    func endPendingSession(_ outcome: CallerSession.Outcome) {
        if let job = pending { endSession(job, outcome) }
    }

    /// Ended sessions stay for `sessionKeepSeconds`, at most `sessionKeepCount` of them.
    func pruneSessions() {
        let now = clock.now
        for (id, entry) in sessions {
            if let ended = entry.ended, now.timeIntervalSince(ended) > DictationRules.sessionKeepSeconds { sessions[id] = nil }
        }
        let ended = sessions.compactMap { id, entry in entry.ended.map { (id, $0) } }.sorted { $0.1 < $1.1 }
        for (id, _) in ended.dropLast(DictationRules.sessionKeepCount) { sessions[id] = nil }
    }

    static func result(_ outcome: CallerSession.Outcome, session: String) -> DictationControlResult {
        switch outcome {
        case .complete(let text): .init(code: 200, status: "complete", session: session, text: text)
        case .cancelled: .init(code: 409, error: "Dictation cancelled", session: session)
        case .failed(let message): .init(code: 500, error: message, session: session)
        }
    }
}
