import Foundation

/// A calibration take that could not be recorded or heard.
public struct CalibrationTakeError: Error, LocalizedError, Sendable, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// One calibration take while it records (App.tsx `calibration`).
struct CalibrationTake {
    var id: String
    var continuation: CheckedContinuation<String, Error>
    var timer: any DictationTimer
}

/// What voice commands need from the coordinator beyond `CommandRouter` (port of App.tsx's
/// `recordCalibration`, `testRoutine` and the early overlay completion of a command's last step).
extension DictationCoordinator {
    /// A take stops by itself after this long: a command name fits easily (`CALIBRATION_SECONDS`).
    public static let calibrationSeconds: Double = 3

    // MARK: Calibration

    /// Records one calibration take with the command path's speech settings (no pause
    /// transcription, cleanup or term fix), so it is heard as a command would be. It is never
    /// routed, pasted or kept in the history; the worker stores its print in `keepPrint`'s folder.
    /// Returns the transcript; throws when a recording is active or the take ends without a result.
    public func recordCalibration(keepPrint: String) async throws -> String {
        guard settings.voiceCommands else { throw CalibrationTakeError("Turn on Voice commands in Settings before calibrating.") }
        guard calibration == nil, status.isArmable else { throw CalibrationTakeError("Finish the active recording first.") }
        let needsModel = loaded != selected && !modelLoading
        let job = Job(id: newID(), paste: false, navigate: false, language: settings.language)
        job.snapshot = settings
        job.calibrate = true
        job.keepPrint = keepPrint
        job.dictionary = settings.dictionaryEnabled ? words.recordingWords(appId: nil) : []
        recordingSession = true
        send(.feedback(.init(state: .arming)))
        pending = job
        commandMode = false
        pauseInFlight = nil
        pauseWaiting = nil
        stopAfterArm = false
        status = .arming
        error = ""
        message = "Calibrating: say the command after the beep"
        pausePreparedSeconds = 0
        return try await withCheckedThrowingContinuation { continuation in
            let id = job.id
            let timer = clock.schedule(after: Self.calibrationSeconds) { [weak self] in
                guard let self, self.pending?.id == id else { return }
                self.stopRecording()
                self.stateChanged()
            }
            calibration = CalibrationTake(id: id, continuation: continuation, timer: timer)
            if needsModel { load() }
            if calibration?.id == id {
                send(.record(.init(sounds: true, microphone: settings.microphone, screenContext: false, pauseTranscription: false, requestId: id)))
            }
            stateChanged()
        }
    }

    /// Calibrate → Pause: the take in progress stops now and is still heard.
    public func stopCalibration() {
        guard pending?.calibrate == true else { return }
        stopRecording()
        stateChanged()
    }

    /// Whether a calibration take records or is being heard.
    public var isCalibrating: Bool { calibration != nil }

    /// The take's result: its transcript goes to the calibration only.
    func calibrationResult(_ text: String) {
        pending = nil
        if recordingSession {
            recordingSession = false
            send(.feedback(.init(state: .complete)))
        }
        status = .ready
        message = "Take heard."
        endCalibration(text: text)
    }

    /// Ends the take with its transcript, or with an error.
    func endCalibration(text: String? = nil, error: String? = nil) {
        guard let take = calibration else { return }
        calibration = nil
        take.timer.cancel()
        if let text { take.continuation.resume(returning: text) } else {
            take.continuation.resume(throwing: CalibrationTakeError(error ?? "Recording ended"))
        }
    }

    // MARK: Command test runs

    /// Saved commands' Run and Try a command's Run: the coordinator shows the command as in
    /// progress (the overlay's processing dots, Escape cancels it through `CommandRouter.cancel`).
    /// Returns false while another recording or command is active.
    public func beginCommandTest(id: String) -> Bool {
        defer { stateChanged() }
        guard pending == nil, !status.isCapturing, status != .transcribing, calibration == nil else { return false }
        let job = Job(id: id, paste: false, navigate: true, language: settings.language)
        job.resultHandled = true
        pending = job
        activeCommand = true
        commandMode = true
        recordingSession = true
        send(.feedback(.init(state: .transcribing)))
        status = .transcribing
        message = "Running command…"
        return true
    }

    /// The test run `id` is still the coordinator's (not cancelled or replaced).
    public func isCommandTestActive(id: String) -> Bool { pending?.id == id && pending?.navigate == true && pending?.resultHandled == true }

    /// The test run ended: the overlay completes (or shows the error) and the card shows `message`.
    public func endCommandTest(id: String, message: String?, failed: Bool) {
        defer { stateChanged() }
        guard isCommandTestActive(id: id) else { return }
        pending = nil
        activeCommand = false
        if recordingSession {
            recordingSession = false
            send(.feedback(.init(state: failed ? .error : .complete)))
        }
        if let message {
            self.message = message
            lastNavigation = message
        }
        status = loaded != nil ? .ready : .idle
    }

    // MARK: Command feedback

    /// The command's last step has started: the waveform goes now, not when the app confirms it
    /// (Spaces confirms a room switch about 0.5 s after the screen moved).
    public func commandLastStepStarted() {
        guard activeCommand, recordingSession else { return }
        recordingSession = false
        send(.feedback(.init(state: .complete)))
        stateChanged()
    }
}
