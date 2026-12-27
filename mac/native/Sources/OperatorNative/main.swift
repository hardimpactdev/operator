import Foundation
import AppKit
import AVFoundation
import ApplicationServices

let outputLock = NSLock()
func emit(_ type: String, _ fields: [String: Any] = [:]) {
    var payload = fields; payload["type"] = type
    // A NaN or infinite number makes JSONSerialization raise an Objective-C exception (an abort),
    // which `try?` cannot catch: check first and drop the event instead.
    guard JSONSerialization.isValidJSONObject(payload) else {
        try? FileHandle.standardError.write(contentsOf: Data("operator-native: dropped a \(type) event that is not valid JSON\n".utf8))
        return
    }
    guard let data = try? JSONSerialization.data(withJSONObject: payload), var line = String(data: data, encoding: .utf8) else {return}
    // Never throws: once Operator is gone its pipe is closed, and FileHandle.write(_:) would raise an
    // Objective-C exception (an abort) instead of failing.
    line += "\n"; outputLock.lock(); try? FileHandle.standardOutput.write(contentsOf: Data(line.utf8)); outputLock.unlock()
}
// `operator-native --pause-check <wav>...`: pause detection on files, for tests (PauseVAD.swift).
if CommandLine.arguments.count > 1 && CommandLine.arguments[1] == "--pause-check" { runPauseCheck(Array(CommandLine.arguments.dropFirst(2))) }
let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory())
// Builds before 2026-10-01 recorded WAVs here; new recordings stay in memory (AudioSessions). The
// folder is only purged below, so its backlog ages out.
let recordings = root.appendingPathComponent("recordings")
// A closed audio pipe must fail the write, not end the helper.
signal(SIGPIPE, SIG_IGN)
// Operator gone (its process ended, so this helper's parent changed): stop at once, without writing.
let appPID = getppid()
let appExit = DispatchSource.makeProcessSource(identifier: appPID, eventMask: .exit, queue: .main)
appExit.setEventHandler { exit(0) }
appExit.resume()
if getppid() != appPID || appPID == 1 { exit(0) }
let recordingArchive = RecordingArchive(root: root) { id, status, message in
    var fields: [String: Any] = ["requestId": id, "status": status]
    if let message { fields["message"] = message }
    emit("audioArchive", fields)
}
let audioSessions = AudioSessions()
let testAudio = TestAudioCapture.configured
if let testAudio { try? FileHandle.standardError.write(contentsOf: Data("operator-native: OPERATOR_TEST_AUDIO: recording \(testAudio.path) instead of the microphone\n".utf8)) }
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let feedback = RecordingFeedback()
let screenContext = ScreenContext()
var screenContextEnabled = false
var recordingSounds = true
/// The keyboard thread's `stopTone` played this recording's stop tone already.
var stopTonePlayed = false
var pauseTranscription = false
var recordingRequestID = ""
var retainRecording = false
// Silero pause detection for the current recording, only with pause transcription on.
var pauseVAD: PauseVAD?
var recorder: AudioCapture?
// Built ahead of the next recording and reused; see prepareMicrophone().
var preparedInput: MicrophoneCapture?
var preparedStale = false
var microphoneUID = ""
var wantsRecording = false
var recordingStart = Date()
var targetPID: pid_t?

// Meter every 20 ms, only while recording, so an idle helper does not wake.
var meterTimer: Timer?
func startMeter() {
    meterTimer?.invalidate()
    meterTimer = Timer.scheduledTimer(withTimeInterval:0.02,repeats:true) {_ in meterTick()}
}
func stopMeter() { meterTimer?.invalidate(); meterTimer = nil }
func meterTick() {
    guard let capture = recorder else { stopMeter(); return }
    emit("level", ["level": capture.level(), "elapsed": Date().timeIntervalSince(recordingStart)])
}
/// Silero found a pause in the current recording: hint the speech worker (through React) to
/// decode up to `cut`. Positions are samples in the recording; `end` is the detecting chunk's end.
/// `sentence`: Operator Dev's cut at a short gap between sentences (SentenceRule), not a pause.
func pauseDetected(requestID: String, end: Int, cut: Int, sentence: Bool) {
    guard pauseTranscription, recorder != nil, recordingRequestID == requestID else { return }
    audioSessions.flush()
    if retainRecording { recordingArchive.flush(requestID) }
    let context = screenContextEnabled ? screenContext.snapshot() : ("", "Screen context disabled or cancelled")
    var fields: [String: Any] = ["requestId": requestID, "endSeconds": Double(end) / 16000, "cutSample": cut,
                                 "context": context.0, "contextSource": context.1]
    if sentence { fields["sentenceCut"] = true }
    emit("audioPause", fields)
}
func permissions() {
    emit("permissions", ["microphone": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "screenCapture": CGPreflightScreenCaptureAccess()])
}
// Activation timing: milliseconds from the hotkey release (or, without one, from reading the
// record command) to each step, one JSON line per recording in activation.log. The line is
// written once the first audio has arrived and the start tone (when enabled) has started.
func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }
var activationMarks: [String: Double] = [:]
var activationInfo: [String: Any] = [:]
var activationReported = false
func markActivation(_ step: String) { activationMarks[step] = nowMs() }
/// Records a step that finishes off the main thread, for the recording `requestID`.
func markActivationLater(_ step: String, requestID: String) {
    let time = nowMs()
    DispatchQueue.main.async {
        guard recordingRequestID == requestID, !activationReported, activationMarks[step] == nil else { return }
        activationMarks[step] = time
        let toneDone = activationInfo["sounds"] as? Bool != true || activationMarks["tone"] != nil
        if activationMarks["firstAudio"] != nil && toneDone { activationReported = true; reportActivation() }
    }
}
func reportActivation() {
    guard let origin = activationMarks["gesture"] ?? activationMarks["read"] else { return }
    var fields = activationInfo
    fields["at"] = ISO8601DateFormatter().string(from: Date())
    for (step, time) in activationMarks where step != "gesture" { fields[step] = ((time - origin) * 10).rounded() / 10 }
    guard JSONSerialization.isValidJSONObject(fields), let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
    let log = root.appendingPathComponent("activation.log")
    if let size = try? log.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 256_000 { try? FileManager.default.removeItem(at: log) }
    if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
    if let handle = try? FileHandle(forWritingTo: log) {
        _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data + Data("\n".utf8)); try? handle.close()
    }
}
/// Builds the input unit for `microphoneUID` before the next recording, so a recording only
/// starts the device. Bluetooth inputs are built per recording instead, so an idle Operator never
/// holds a headset microphone.
func prepareMicrophone() {
    guard testAudio == nil, recorder == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
    if let input = preparedInput, input.requestedUID == microphoneUID, input.stillValid() { return }
    preparedInput = nil
    guard let device = MicrophoneCapture.resolve(uid: microphoneUID).device, !device.bluetooth else { return }
    do { preparedInput = try MicrophoneCapture(uid: microphoneUID) }
    catch { emit("log", ["message": "Could not prepare the microphone: \(error.localizedDescription)"]) }
}
/// Starts the prepared unit when it still fits, otherwise builds one. A reused unit that fails
/// to start is rebuilt once: its device can change without a notification.
func startCapture() throws -> AudioCapture {
    let requestID = recordingRequestID
    func begin(_ capture: AudioCapture, reused: Bool) throws {
        markActivation("prepared")
        activationInfo.merge(["reused": reused, "device": capture.deviceName, "bluetooth": capture.bluetooth]) { $1 }
        capture.onFirstAudio = { markActivationLater("firstAudio", requestID: requestID) }
        let vad = pauseVAD, retain = retainRecording
        let listener: ([Int16]) -> Void = { pcm in
            if retain { recordingArchive.append(requestID, samples: pcm) }
            vad?.append(pcm)
        }
        capture.begin(session: requestID, sessions: audioSessions, listener: listener)
        markActivation("opened")
        try capture.start()
    }
    if let testAudio {
        let capture = try TestAudioCapture(url: testAudio)
        try begin(capture, reused: false)
        return capture
    }
    let reusable = preparedInput.flatMap { $0.requestedUID == microphoneUID && $0.stillValid() ? $0 : nil }
    preparedInput = nil
    if let capture = reusable, (try? begin(capture, reused: true)) != nil { return capture }
    let capture = try MicrophoneCapture(uid: microphoneUID)
    try begin(capture, reused: false)
    return capture
}
func beginRecording() {
    guard recorder == nil else {return}
    wantsRecording = true
    stopTonePlayed = false
    let status = testAudio != nil ? AVAuthorizationStatus.authorized : AVCaptureDevice.authorizationStatus(for: .audio)
    if status == .notDetermined {
        // Allowed after the recording was cancelled or stopped: nothing to start, and no error.
        AVCaptureDevice.requestAccess(for: .audio) { allowed in DispatchQueue.main.async {
            if !allowed {emit("error", ["message":"Microphone access was denied. Enable Operator in System Settings → Privacy & Security → Microphone."])}
            else if wantsRecording {beginRecording()}
            permissions()
        } }
        return
    }
    guard status == .authorized else {emit("error", ["message":"Enable microphone access in System Settings → Privacy & Security → Microphone."]);return}
    targetPID = FrontmostPID.current()
    note("recording \(recordingRequestID) target pid=\(targetPID ?? -1), workspace pid=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)")
    audioSessions.begin(recordingRequestID)
    if retainRecording { recordingArchive.begin(recordingRequestID) }
    if pauseTranscription {
        let requestID = recordingRequestID
        pauseVAD = PauseVAD { end, cut, sentence in DispatchQueue.main.async { pauseDetected(requestID: requestID, end: end, cut: cut, sentence: sentence) } }
    }
    do {
        let capture: AudioCapture
        do { capture = try startCapture() } catch { audioSessions.release(recordingRequestID); recordingArchive.finish(recordingRequestID, discard: true); endPauseDetection(); throw error }
        markActivation("started")
        recorder = capture; recordingStart = Date()
        note("recording \(recordingRequestID) started (\(capture.deviceName))")
        startMeter()
        feedback.show("recording")
        markActivation("cue")
        activationInfo["sounds"] = recordingSounds
        if recordingSounds {
            let requestID = recordingRequestID
            feedback.hold()
            feedback.sound(start: true) { markActivationLater("tone", requestID: requestID) }
        }
        emit("recording", ["requestId": recordingRequestID, "navigationContext": captureRecordingContext(pid: targetPID),
                           "inputDevice": ["name": capture.deviceName, "bluetooth": capture.bluetooth, "fellBack": capture.fellBack]])
        markActivation("recordingEvent")
        if screenContextEnabled, let pid = targetPID {
            // Lets post-processing prefill its reference line with the screen terms before the stop.
            let requestID = recordingRequestID
            screenContext.onText = { text, source in
                guard recorder != nil, recordingRequestID == requestID else { return }
                emit("screenContextReady", ["requestId": requestID, "context": text, "contextSource": source])
            }
            screenContext.start(pid: pid)
        }
    } catch { emit("error", ["message":error.localizedDescription]) }
}
func endPauseDetection() {
    pauseVAD?.finish()
    pauseVAD?.report(recordingRequestID)
    pauseVAD = nil
}
/// One line per recording start and end on stderr; Operator keeps them in helpers.log.
func note(_ text: String) {
    try? FileHandle.standardError.write(contentsOf: Data("operator-native: \(text)\n".utf8))
}
func stopRecording(cancel: Bool = false, reason: String? = nil) {
    wantsRecording = false
    let context = cancel || !screenContextEnabled ? ("", "Screen context disabled or cancelled") : screenContext.take()
    screenContext.reset()
    guard let capture = recorder else {stopMeter(); return}
    capture.stop(); recorder = nil; stopMeter()
    if !cancel { audioSessions.flush() }
    if retainRecording { recordingArchive.finish(recordingRequestID, discard: cancel) }
    note("recording \(recordingRequestID) \(cancel ? "cancelled (\(reason ?? "cancel"))" : "stopped") after \(String(format: "%.1f", Date().timeIntervalSince(recordingStart))) s, \(audioSessions.count(recordingRequestID) ?? 0) samples")
    let vad = pauseVAD
    pauseVAD = nil
    if cancel { vad?.finish(); vad?.report(recordingRequestID) }
    // Keep the unit for the next recording unless a device change made it stale.
    if let microphone = capture as? MicrophoneCapture, !microphone.bluetooth && !preparedStale { preparedInput = microphone }
    preparedStale = false
    DispatchQueue.main.async { prepareMicrophone() }
    if recordingSounds && !stopTonePlayed {
        let id = recordingRequestID, asked = nowMs()
        feedback.sound(start: false) { note("recording \(id) stop sound \(String(format: "%.0f", nowMs() - asked)) ms after the stop") }
    }
    if recordingSounds { feedback.letGo(after: 1) }
    feedback.show(cancel ? "cancelled" : "transcribing")
    if cancel {audioSessions.release(recordingRequestID);emit("cancelled", ["requestId": recordingRequestID]);return}
    // The samples stay in memory (here and in the speech worker) until React releases them.
    var fields: [String: Any] = ["requestId": recordingRequestID, "samples": audioSessions.count(recordingRequestID) ?? 0, "duration":Date().timeIntervalSince(recordingStart), "name":"Voice recording", "recorded":true, "context":context.0, "contextSource":context.1]
    guard let vad else { emit("audio", fields); return }
    // Silero finishes the queued chunks first (about a millisecond), so `speechEnd` tells the speech
    // worker whether it heard speech after the last pause: a silent tail is not decoded. Without
    // an answer in 300 ms the tail is decoded as before.
    vad.complete(timeout: 0.3) { stats in
        DispatchQueue.main.async {
            if let stats, stats.error == nil { fields["speechEnd"] = stats.speechEnd }
            emit("audio", fields)
        }
    }
    vad.report(recordingRequestID)
}
let pasteClipboard: PasteClipboard = {
    let clipboard = PasteClipboard()
    clipboard.report = { note($0) }
    return clipboard
}()
/// Learn from corrections: reports only the changed words, never the text around them.
let correctionWatcher = CorrectionWatcher { request, correction in
    emit("observedCorrection", ["requestId": request.requestId, "pasted": correction.pasted, "edited": correction.edited,
                                "appId": request.appId, "appName": request.appName])
}
func paste(_ text: String, requestId: String, language: String? = nil, protectedWords: Set<String> = [], watchCorrections: Bool = false) {
    func copyAndSkip(_ message: String) {
        submitRequests.remove(requestId)
        if pasteClipboard.prepare(text, requestId: requestId) {
            pasteClipboard.finish(requestId: requestId, dispatched: false)
        }
        note("paste \(requestId) skipped: \(message)")
        emit("pasteSkipped", ["requestId":requestId,"message":message])
    }
    guard let pid = targetPID, let target = NSRunningApplication(processIdentifier: pid), target.bundleIdentifier != ProductIdentity.bundleID, target.bundleIdentifier != (ProductIdentity.bundleID + ".dev"), target.bundleIdentifier != Bundle.main.bundleIdentifier else {
        note("paste \(requestId) rejected target pid=\(targetPID ?? -1), bundle=\(targetPID.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier } ?? "unknown")")
        copyAndSkip("Automatic paste unavailable. Transcript copied to your clipboard.")
        return
    }
    // Copy is safe when focus changes; sending a shortcut to the new app is not.
    guard FrontmostPID.current() == pid else {
        copyAndSkip("Focus changed while transcribing. Transcript copied to your clipboard.")
        return
    }
    let check = pasteTarget(pid: pid)
    if case .nothingFocused = check {
        copyAndSkip("Nothing had keyboard focus to paste into. Transcript copied to your clipboard.")
        return
    }
    var toCopy = text
    if case .readable(let element, let snapshot) = check,
       let liveCursor = CursorReader.read(element: element, snapshot: snapshot, bundleID: target.bundleIdentifier ?? "") {
        toCopy = CursorInsertion.apply(text, context: liveCursor, language: language, protectedWords: protectedWords)
    }
    guard pasteClipboard.prepare(toCopy, requestId: requestId) else {
        emit("error", ["requestId":requestId,"message":"Could not copy the transcript to the clipboard."])
        return
    }
    pasteChecks[requestId] = check
    if watchCorrections, case .readable = check {
        correctionWatcher.prepare(CorrectionRequest(requestId: requestId, text: toCopy, pid: pid,
                                                    appId: target.bundleIdentifier ?? "", appName: target.localizedName ?? ""))
    }
    // No wait: other processes read the new clipboard at once (tested on macOS 27).
    emit("pasteKey", ["requestId":requestId])
    if watchCorrections, case .readable(let element, let before) = check {
        correctionWatcher.noteReplaced(requestId: requestId, element: element, selection: before.selection)
    }
}
/// Each paste's focused element before ⌘V, until the paste result arrives.
var pasteChecks: [String: PasteTarget] = [:]
/// After ⌘V was sent, restore the clipboard as soon as the focused text's length or selection
/// changed (1.2 s later when it cannot be read); both staying the same means the paste did not
/// land, so the transcript stays on the clipboard and React marks it "Not pasted".
func finishPaste(requestId: String, dispatched: Bool) {
    let check = pasteChecks.removeValue(forKey: requestId)
    let submit = submitRequests.remove(requestId) != nil && dispatched
    guard dispatched, case .readable(let element, let before)? = check else {
        correctionWatcher.discard(requestId: requestId)
        pasteClipboard.finish(requestId: requestId, dispatched: dispatched)
        // Nothing to watch (a view whose text Accessibility cannot read): give the app a moment.
        if submit { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { pressReturn(requestId: requestId) } }
        return
    }
    PasteCheck.watch(element, before: before) { landed in
        guard pasteClipboard.isPending(requestId: requestId) else { return }
        pasteClipboard.finish(requestId: requestId, dispatched: landed != false, landed: landed == true)
        if landed == false { note("paste \(requestId) did not land: the focused text stayed at \(before.length.map(String.init) ?? "?") characters, selection \(before.selection.map { "\($0.location)+\($0.length)" } ?? "?")"); emit("pasteFailed", ["requestId":requestId,"message":"The paste did not reach a text field. Transcript copied to your clipboard."]) }
        else if submit { pressReturn(requestId: requestId) }
        // Last, so watching never holds up the paste or Return.
        if landed == true { correctionWatcher.arm(requestId: requestId, element: element, selection: before.selection) }
        else { correctionWatcher.discard(requestId: requestId) }
    }
}
/// Dictations finished with Return: after their paste lands, Rust presses Return.
var submitRequests: Set<String> = []
/// Asks the main app to press Return, only while the app that got the paste is still in front.
func pressReturn(requestId: String) {
    guard let pid = targetPID, FrontmostPID.current() == pid else {
        emit("log", ["message":"Return not pressed: the app changed after the paste."]); return
    }
    emit("submitKey", ["requestId":requestId])
}

let registeredControls: RegisteredControls = {
    let path = URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("skills.json")
    let data = try? Data(contentsOf:path)
    let object = data.flatMap { try? JSONSerialization.jsonObject(with:$0) } as? [String:Any]
    let apps = object?["apps"] as? [String:[String:[String]]] ?? [:]
    return RegisteredControls(registry:apps) { fields in emit("navigationPositioned",fields) }
}()
func handle(_ command:[String:Any]) {
    switch command["action"] as? String {
    // Voice command actions, the registered-controls trial and the T3 named-control adapter.
    case "ensureRegisteredControl":
        guard let id=command["requestId"] as? String else {return}
        if command["recordingWindow"] as? Bool == true && !recordedControlWindowMatches(bundleID:command["bundleId"] as? String ?? "") {
            emit("navigationPositioned",["requestId":id,"status":"failed","code":"context_changed","message":"The recording-start window is no longer focused. No control was pressed."]);return
        }
        registeredControls.run(id:id,appID:command["bundleId"] as? String ?? "",skill:command["skill"] as? String ?? "",desired:command["desired"] as? String ?? "",trial:command["trial"] as? Bool == true)
    case "ensureAppControl":
        if let requestID = command["requestId"] as? String {
            guard ["com.nckrtl.conn", "com.t3tools.t3code"].contains(command["bundleId"] as? String ?? ""),
                  let control = command["control"] as? String,
                  ["integrated_browser", "terminal"].contains(control) else {
                emit("navigationPositioned", ["requestId":requestID,"status":"failed","code":"unsupported_control","message":"No verified adapter for this app control."]); return
            }
            runAppBrowserTrial(requestID: requestID, control: control)
        }
    case "openNavigationURL":
        if let url=command["url"] as? String, let requestID=command["requestId"] as? String {
            openNavigationURL(url,browserID:command["browserId"] as? String,layout:command["layout"] as? String ?? "none",displayID:command["displayId"] as? String,requestID:requestID)
        }
    case "openLink":
        if let url=command["url"] as? String, let requestID=command["requestId"] as? String { openCustomLink(url,requestID:requestID) }
    case "manageNavigationApp":
        if let bundle = command["bundleId"] as? String, let operation = command["operation"] as? String, let requestID = command["requestId"] as? String {
            manageNavigationApp(bundleID:bundle,operation:operation,requestID:requestID)
        }
    case "positionNavigationWindow":
        if let bundle = command["bundleId"] as? String, let layout = command["layout"] as? String, let requestID = command["requestId"] as? String {
            navigationPlacementID = requestID
            positionNavigationWindow(bundleID:bundle,layout:layout,requestID:requestID,displayID:command["displayId"] as? String)
        }
    case "cancelNavigationWindow":
        registeredControls.cancel(command["requestId"] as? String)
        if command["requestId"] == nil || command["requestId"] as? String == navigationPlacementID { navigationPlacementID = nil }
    case "ping": permissions();emit("online")
    case "permissions":
        AVCaptureDevice.requestAccess(for:.audio) {_ in DispatchQueue.main.async {permissions()}}
    case "checkPermissions":permissions()
    case "microphones": emit("microphones", Microphones.payload())
    case "prepareScreenContext": ScreenOCR.warmUp()
    case "screenPermission":
        if CGPreflightScreenCaptureAccess() {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
        } else if !CGRequestScreenCaptureAccess() {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
        }
        permissions()
    case "record":
        // Never overwrite the settings or request ID of a recording in progress.
        guard recorder == nil else { emit("log", ["message": "Ignored a record command during a recording."]); return }
        correctionWatcher.cancel()
        activationMarks = ["read": command["_readAt"] as? Double ?? nowMs(), "handled": nowMs()]
        activationReported = false
        if let gesture = command["gestureAt"] as? Double { activationMarks["gesture"] = gesture }
        activationInfo = ["source": command["source"] as? String ?? "app"]
        // The hotkey path starts here without React, so the helper shows arming itself.
        if command["source"] as? String == "hotkey" { feedback.show("arming") }
        registeredControls.cancel(); navigationPlacementID = nil
        screenContextEnabled = command["screenContext"] as? Bool ?? false
        recordingSounds = command["sounds"] as? Bool ?? true
        pauseTranscription = command["pauseTranscription"] as? Bool ?? false
        recordingRequestID = command["requestId"] as? String ?? ""
        retainRecording = command["retainRecording"] as? Bool ?? false
        microphoneUID = command["microphone"] as? String ?? ""
        beginRecording()
    case "feedback":
        if recorder == nil { feedback.show(command["state"] as? String ?? "hidden") }
    case "stop":stopRecording()
    case "warmOutput":
        // A press of the shortcut while no recording runs: a double tap may follow.
        if recorder == nil && recordingSounds { feedback.wake(for: 2) }
    case "stopTone":
        // The finishing key, straight from the keyboard thread; the stop follows from the app.
        guard recorder != nil, recordingSounds, !stopTonePlayed else { return }
        stopTonePlayed = true
        let id = recordingRequestID, key = command["at"] as? Double ?? nowMs()
        feedback.sound(start: false) { note("recording \(id) stop sound \(String(format: "%.0f", nowMs() - key)) ms after the key") }
    case "cancel":
        // A cancel for a hotkey request React did not adopt must not end another recording.
        if let id = command["requestId"] as? String, id != recordingRequestID { return }
        stopRecording(cancel:true, reason: command["reason"] as? String)
    case "prepareMicrophone":
        microphoneUID = command["microphone"] as? String ?? ""
        prepareMicrophone()
    case "releaseAudio":
        // After the matching result, cancellation or error: free this copy and the worker's.
        if let requestID = command["requestId"] as? String, !(recorder != nil && requestID == recordingRequestID) { audioSessions.release(requestID) }
    case "replayAudio":
        // A new speech worker has no audio yet: send every kept session again.
        audioSessions.replay()
    case "cancelPaste":if let requestID = command["requestId"] as? String { pasteClipboard.cancel(requestId: requestID); correctionWatcher.discard(requestId: requestID) }
    case "cancelCorrectionWatch": correctionWatcher.cancel()
    case "paste":
        correctionWatcher.cancel()
        guard let text=command["text"] as? String,!text.isEmpty else { break }
        if command["submit"] as? Bool == true, let id = command["requestId"] as? String { submitRequests.insert(id) }
        let language = command["language"] as? String
        let protectedWords = Set(command["protectedWords"] as? [String] ?? [])
        paste(text, requestId: command["requestId"] as? String ?? "", language: language, protectedWords: protectedWords,
              watchCorrections: command["watchCorrections"] as? Bool == true)
    case "pasteResult":
        finishPaste(requestId: command["requestId"] as? String ?? "", dispatched: command["dispatched"] as? Bool ?? false)
    case "copy":NSPasteboard.general.clearContents();NSPasteboard.general.setString(command["text"] as? String ?? "",forType:.string);emit("copied")
    default:emit("log",["message":"Unknown native action: \(command["action"] as? String ?? "none")"])
    }
}
// Recordings from older builds (WAVs) are removed after seven days; the emptied folder goes too.
if let files=try? FileManager.default.contentsOfDirectory(at:recordings,includingPropertiesForKeys:[.creationDateKey]) {
    for file in files {if let date=try? file.resourceValues(forKeys:[.creationDateKey]).creationDate,Date().timeIntervalSince(date)>604800 {try? FileManager.default.removeItem(at:file)}}
    if (try? FileManager.default.contentsOfDirectory(atPath:recordings.path))?.isEmpty == true {try? FileManager.default.removeItem(at:recordings)}
}
DispatchQueue.global().async {
    while let line=readLine() {if let data=line.data(using:.utf8),var command=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] {command["_readAt"]=nowMs();let received=command;DispatchQueue.main.async {handle(received)}}}
    DispatchQueue.main.async {stopRecording(cancel:true);recordingArchive.drain();NSApplication.shared.terminate(nil)}
}
Microphones.watch {
    emit("microphones", Microphones.payload())
    // A device or default-input change can invalidate the prepared unit.
    if recorder == nil { preparedInput = nil; prepareMicrophone() } else { preparedStale = true }
}
emit("online");permissions();emit("microphones", Microphones.payload());app.run()
