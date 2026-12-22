import Foundation
import Testing
import OperatorCore
@testable import OperatorCommands

/// The command scenarios of scripts/warmup.test.tsx, ported by name: the real coordinator and
/// the real command router, with a fake helper channel (it answers operator-native's command actions),
/// a fake macOS side and a manual clock.
@MainActor
@Suite("Command scenarios (warmup.test.tsx)")
struct CommandScenarioTests {
    let h = CommandHarness()
    let t3 = "com.t3tools.t3code"

    @Test("a voice command runs locally without pasting")
    func runsLocally() async {
        h.hotkeyResult("Open T3"); await h.settle()
        #expect(h.system.opened.count == 1)
        #expect(h.commands("paste").isEmpty)
        #expect(h.c.status == .ready)
    }

    @Test("command text no local rule matches is pasted as dictation")
    func pastedAsDictation() async {
        let id = h.hotkeyResult("Hello there"); await h.settle()
        #expect(h.system.opened.isEmpty)
        #expect(h.commands("paste").first?["text"]?.string == "Hello there")
        #expect(h.run(id)?.status == .dictation)
    }

    @Test("an unavailable app inventory falls back to paste")
    func inventoryUnavailable() async {
        h.system.inventoryFails = true
        h.hotkeyResult("Open T3"); await h.settle()
        #expect(h.system.opened.isEmpty)
        #expect(h.commands("paste").count == 1)
    }

    @Test("cancelling while the command is checked prevents a late launch and paste")
    func cancelWhileChecked() async {
        h.system.holds = true
        h.hotkeyResult("Open T3"); await h.settle()
        #expect(h.c.status == .transcribing)
        h.c.cancel()
        h.system.release(); await h.settle()
        #expect(h.system.opened.isEmpty)
        #expect(h.commands("paste").isEmpty)
    }

    @Test("API recordings never run commands")
    func apiRecordings() async {
        h.loaded(); h.control("start", id: "api", paste: true); h.emit("recording"); h.control("stop"); h.audio()
        h.result(h.transcribeID, "Open T3"); await h.settle()
        #expect(h.system.inventories == 0)
        #expect(h.commands("paste").count == 1)
    }

    @Test("duplicate results while a command is checked run it once")
    func duplicateResults() async {
        h.system.holds = true
        let id = h.hotkeyResult("Open T3"); await h.settle()
        h.result(id, "Open T3"); await h.settle()
        #expect(h.system.inventories == 1)
        h.system.release(); await h.settle()
        #expect(h.system.opened.count == 1)
        #expect(h.commands("paste").isEmpty)
    }

    @Test("voice-command switch off preserves hotkey dictation")
    func switchOff() async {
        h.voice.isEnabled = false
        h.hotkeyResult("Open T3", gesture: .double); await h.settle()
        #expect(h.system.inventories == 0)
        #expect(h.commands("paste").count == 1)
    }

    @Test("ordinary dictation never runs a command, even for an app-opening phrase")
    func ordinaryDictation() async {
        h.hotkeyResult("Open T3", gesture: .double); await h.settle()
        #expect(h.system.inventories == 0)
        #expect(h.system.opened.isEmpty)
        #expect(h.commands("paste").first?["text"]?.string == "Open T3")
    }

    @Test("command chord finishes capture without upgrading ordinary dictation")
    func chordFinishesDictation() async {
        h.loaded(); h.gesture(.double); h.emit("recording")
        h.gesture(.command); h.audio()
        h.result(h.transcribeID, "Open T3"); await h.settle()
        #expect(h.system.inventories == 0)
        #expect(h.commands("paste").count == 1)
    }

    @Test("disabled command shortcut does not start a recording")
    func disabledShortcut() {
        h.loaded(); h.voice.isEnabled = false; h.gesture(.command)
        #expect(h.commands("record").isEmpty)
    }

    @Test("command chord can finish while microphone arms without changing mode")
    func chordWhileArming() async {
        h.loaded(); h.gesture(.command)
        h.gesture(.command)
        h.emit("recording")
        #expect(h.commands("stop").count == 1)
        h.audio()
        h.result(h.transcribeID, "Open T3"); await h.settle()
        #expect(h.system.inventories == 1)
    }

    @Test("one command opens a named app and positions its window before completion")
    func opensAndPositions() async {
        let id = h.hotkeyResult("Open T3 to the right"); await h.settle()
        #expect(h.system.opened.count == 1)
        let placed = h.commands("positionNavigationWindow").first { $0["layout"]?.string == "right_half" }
        #expect(placed?["bundleId"]?.string == t3 && placed?["displayId"]?.string == "1")
        #expect(h.commands("positionNavigationWindow").allSatisfy { $0["requestId"]?.string?.hasPrefix(id) == true })
        #expect(h.commands("paste").isEmpty)
    }

    @Test("Close T3 dispatches only its native lifecycle operation", arguments: [("close_window", "Close T3"), ("quit_app", "Quit T3"), ("kill_app", "Kill T3")])
    func lifecycleOperation(action: String, phrase: String) async {
        h.hotkeyResult(phrase); await h.settle()
        #expect(h.commands("manageNavigationApp").first?["operation"]?.string == action)
        #expect(h.commands("manageNavigationApp").first?["bundleId"]?.string == t3)
        #expect(h.system.opened.isEmpty)
        #expect(h.commands("positionNavigationWindow").isEmpty)
        #expect(h.commands("paste").isEmpty)
        #expect(h.c.status == .ready)
    }

    @Test("Close T3 with a pending save dialog never pastes or escalates", arguments: ["Close T3", "Quit T3", "Kill T3"])
    func lifecyclePending(phrase: String) async {
        h.channel.navigationOutcome = ["status": "partial", "code": "close_pending", "message": "Save dialog is open"]
        h.hotkeyResult(phrase); await h.settle()
        #expect(h.commands("manageNavigationApp").count == 1)
        #expect(h.commands("paste").isEmpty)
        #expect(h.c.status == .ready)
    }

    @Test("spoken T3 variants and <app> <direction> run locally")
    func spokenVariants() async {
        h.hotkeyResult("D three left."); await h.settle()
        #expect(h.system.opened == [t3])
        let placed = h.commands("positionNavigationWindow").first { $0["layout"]?.string == "left_half" }
        #expect(placed?["bundleId"]?.string == t3 && placed?["displayId"]?.string == "1")
        #expect(h.commands("paste").isEmpty)
    }

    @Test("full screen maximizes the recording-start app without opening anything")
    func fullScreen() async {
        h.loaded(); h.gesture(.command)
        h.emit("recording", ["navigationContext": ["appId": .string(t3), "appName": "T3 Code", "pointerDisplayId": "2"]])
        h.gesture(.single); h.audio()
        h.result(h.transcribeID, "Full screen."); await h.settle()
        #expect(h.system.opened.isEmpty)
        let placed = h.commands("positionNavigationWindow")
        #expect(placed.count == 1)
        #expect(placed.first?["bundleId"]?.string == t3 && placed.first?["layout"]?.string == "maximize" && placed.first?["displayId"]?.string == "2")
        #expect(h.commands("paste").isEmpty)
    }

    @Test("a named display moves the window there and keeps its size")
    func namedDisplay() async {
        h.hotkeyResult("T3 to the XDR"); await h.settle()
        let moved = h.commands("positionNavigationWindow").first { $0["displayId"]?.string == "2" }
        #expect(moved?["bundleId"]?.string == t3 && moved?["layout"]?.string == "none")
        #expect(h.commands("paste").isEmpty)
    }

    @Test("Force quit T3 kills it through the lifecycle executor")
    func forceQuit() async {
        h.hotkeyResult("Force quit T3"); await h.settle()
        #expect(h.commands("manageNavigationApp").first?["operation"]?.string == "kill_app")
        #expect(h.commands("manageNavigationApp").first?["bundleId"]?.string == t3)
        #expect(h.commands("paste").isEmpty)
    }

    @Test("a spoken web address opens in the browser when it is the only candidate")
    func webAddress() async {
        let id = h.hotkeyResult("Open github dot com"); await h.settle()
        let opened = h.commands("openNavigationURL").first
        #expect(opened?["url"]?.string == "https://github.com/" && opened?["layout"]?.string == "none")
        #expect(opened?["requestId"]?.string?.hasPrefix(id) == true)
        #expect(h.commands("paste").isEmpty)
    }

    @Test("matches no local rule and is pasted", arguments: ["Open dutch laravel foundation dot nl", "T3 to the Dell", "D three D left."])
    func noLocalRule(text: String) async {
        h.hotkeyResult(text); await h.settle()
        #expect(h.commands("openNavigationURL").isEmpty)
        #expect(h.commands("positionNavigationWindow").isEmpty)
        #expect(h.commands("paste").first?["text"]?.string == text)
    }

    @Test("cancelling lifecycle verification suppresses late completion and paste")
    func cancelVerification() async {
        h.channel.navigationOutcome = nil
        h.hotkeyResult("Quit T3"); await h.settle()
        let sent = h.commands("manageNavigationApp").last
        h.c.cancel()
        h.emit("navigationPositioned", ["requestId": sent?["requestId"] ?? .null, "status": "partial", "code": "pending", "message": "Pending"]); await h.settle()
        #expect(h.commands("copy").isEmpty)
        #expect(h.commands("paste").isEmpty)
        #expect(h.c.message == "Command cancelled")
        #expect(h.commands("cancelNavigationWindow").contains { $0["requestId"] == sent?["requestId"] })
    }

    @Test("compound command executes verified steps once without a planner call or paste")
    func compound() async {
        var plannerCalls = 0
        h.voice.planner = { _, _ in plannerCalls += 1; throw CommandError("no") }
        let id = h.hotkeyResult("Open T3 Code and open its browser"); await h.settle()
        #expect(plannerCalls == 0)
        #expect(h.system.opened.count == 1)
        #expect(h.commands("positionNavigationWindow").count == 1)
        #expect(h.commands("ensureAppControl").count == 1)
        #expect(h.commands("paste").isEmpty)
        #expect(h.run(id)?.status == .completed)
        #expect(h.c.lastNavigation == "2 steps verified")
    }

    @Test("failed compound command never pastes after an attempted action")
    func failedCompound() async {
        h.channel.navigationOutcome = ["status": "failed", "code": "missing", "message": "Missing window"]
        let id = h.hotkeyResult("Open T3 Code and open its browser"); await h.settle()
        #expect(h.commands("ensureAppControl").isEmpty)
        #expect(h.commands("paste").isEmpty)
        #expect(h.run(id)?.status == .failed)
        #expect(h.c.lastNavigation == "Missing window")
    }

    @Test("an unknown compound tail runs nothing and is pasted")
    func unknownTail() async {
        h.hotkeyResult("Open T3 Code and send a message"); await h.settle()
        #expect(h.system.opened.isEmpty)
        #expect(h.commands("paste").count == 1)
    }

    @Test("the online planner is never asked, even with an older build's stored setting")
    func plannerOff() async {
        var plannerCalls = 0
        h.voice.planner = { _, _ in plannerCalls += 1; throw CommandError("no") }
        h.hotkeyResult("Bring T3 forward and reveal its browser"); await h.settle()
        #expect(plannerCalls == 0)
        #expect(h.commands("paste").count == 1)
        #expect(!Skills.onlinePlanner && !Skills.controlTrial)
    }

    @Test("completion API cannot turn an executing compound into dictation or disable Escape")
    func completionDuringCompound() async {
        h.channel.navigationOutcome = nil
        h.hotkeyResult("Open T3 and open its browser"); await h.settle()
        h.control("stopAndWait", id: "external")
        #expect(h.replies["external"]?.code == 409)
        h.gesture(.escape)
        #expect(h.c.message == "Command cancelled")
        #expect(h.commands("paste").isEmpty)
    }

    @Test("command transcription keeps Escape cancellable without unloading the speech model")
    func escapeKeepsModel() async {
        h.loaded()
        h.gesture(.command); h.emit("recording"); h.gesture(.single); h.audio()
        let job = h.transcribeID
        h.gesture(.escape)
        #expect(h.c.status == .ready)
        #expect(h.c.loaded == "cohere-transcribe")
        #expect(h.channel.restarts.isEmpty)
        h.result(job, "Open T3 and open its browser"); await h.settle()
        #expect(h.system.opened.isEmpty)
        #expect(h.commands("paste").isEmpty)
        #expect(h.feedback().last == "cancelled")
    }

    @Test("routine indicator persists until Escape and late native success cannot continue")
    func indicatorPersists() async {
        h.channel.navigationOutcome = nil
        h.hotkeyResult("Open T3 and open its browser"); await h.settle()
        #expect(h.feedback().last == "transcribing")
        let sent = h.commands("positionNavigationWindow").last
        h.gesture(.escape)
        h.emit("navigationPositioned", ["requestId": sent?["requestId"] ?? .null, "status": "success", "code": "app_focused", "message": "late"]); await h.settle()
        #expect(h.commands("ensureAppControl").isEmpty)
        #expect(h.commands("paste").isEmpty)
        #expect(h.feedback().last == "cancelled")
        #expect(h.c.message == "Command cancelled")
    }

    @Test("completion request cannot downgrade command capture to dictation before Escape")
    func completionCannotDowngrade() async {
        h.loaded(); h.gesture(.command); h.emit("recording")
        h.control("stopAndWait", id: "command-completion")
        #expect(h.replies["command-completion"]?.code == 409)
        h.control("stop"); h.audio()
        let id = h.transcribeID
        h.gesture(.escape)
        h.result(id, "Open Chrome"); await h.settle()
        #expect(h.commands("paste").isEmpty)
        #expect(h.commands("copy").isEmpty)
    }

    @Test("Escape during pending command fallback cancels native paste and ignores late acknowledgement")
    func escapeDuringFallback() async {
        let id = h.hotkeyResult("Unsupported command"); await h.settle()
        #expect(h.commands("paste").count == 1)
        #expect(h.feedback().last == "transcribing")
        h.gesture(.escape)
        #expect(h.commands("cancelPaste").last?["requestId"]?.string == id)
        #expect(h.run(id)?.status == .cancelled)
        #expect(h.runs.runs.first { $0.id == id }?.mode == .routine)
        #expect(h.c.message == "Command cancelled")
        #expect(h.feedback().last == "cancelled")
        h.emit("pasted", ["requestId": .string(id)])
        #expect(h.c.message == "Command cancelled")
        #expect(h.commands("copy").isEmpty)
    }

    @Test("menu history follows last recording mode including cancellation")
    func menuHistory() {
        h.loaded()
        var view = PanelView.transcriptions
        func gesture(_ gesture: DictationGesture) {
            let had = h.c.hasActiveRecording
            h.gesture(gesture)
            if let next = CommandActivity.view(after: h.c, hadRecording: had) { view = next }
        }
        gesture(.command)
        #expect(view == .commands)
        gesture(.escape)
        #expect(view == .commands)
        h.emit("cancelled")
        gesture(.double)
        #expect(view == .transcriptions)
    }

    @Test("unique installed-name shorthand opens locally without model or paste")
    func shorthand() async {
        var plannerCalls = 0
        h.voice.planner = { _, _ in plannerCalls += 1; throw CommandError("no") }
        h.hotkeyResult("Open T3"); await h.settle()
        #expect(plannerCalls == 0)
        #expect(h.system.inventories == 1)
        #expect(h.system.opened.first == t3)
        #expect(h.commands("positionNavigationWindow").count == 1)
        #expect(h.commands("paste").isEmpty)
    }

    @Test("room switch runs Rooms locally without model or paste")
    func roomSwitch() async {
        h.hotkeyResult("Room DLF and open T3"); await h.settle()
        #expect(h.system.rooms == ["dlf"])
        #expect(h.system.opened.first == t3)
        #expect(h.system.calls.firstIndex(of: "room:dlf")! < h.system.calls.firstIndex(of: "open:\(t3)")!)
        #expect(h.commands("paste").isEmpty)
    }

    @Test("a bare known room name switches rooms locally")
    func bareRoom() async {
        h.hotkeyResult("Orbit."); await h.settle()
        #expect(h.system.rooms == ["orbit"])
        #expect(h.commands("paste").isEmpty)
    }

    @Test("ordinary dictation never switches rooms")
    func dictationNoRooms() async {
        h.hotkeyResult("Room DLF", gesture: .double); await h.settle()
        #expect(h.system.rooms.isEmpty)
        #expect(h.commands("paste").count == 1)
    }

    @Test("ordinary dictation skips the local opening inventory")
    func dictationNoInventory() async {
        h.hotkeyResult("Open T3", gesture: .double); await h.settle()
        #expect(h.system.inventories == 0)
        #expect(h.system.opened.isEmpty)
        #expect(h.commands("paste").count == 1)
    }

    @Test("bare app shorthand uses the same local activation path")
    func bareShorthand() async {
        h.hotkeyResult("T3"); await h.settle()
        #expect(h.system.opened.first == t3)
        #expect(h.commands("paste").isEmpty)
    }

    @Test("commands and dictation both transcribe with Cohere Transcribe")
    func cohere() {
        h.loaded()
        h.gesture(.command); h.emit("recording"); h.gesture(.single); h.audio()
        #expect(h.commands("transcribe").last?["model"]?.string == "cohere-transcribe")
        #expect(h.commands("transcribe").last?["matchPrints"]?.bool == true)
        h.gesture(.escape); h.emit("cancelled")
        h.gesture(.double); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.commands("transcribe").last?["model"]?.string == "cohere-transcribe")
        #expect(h.commands("unload").isEmpty)
    }

    @Test("a late command result after Escape cannot execute or paste")
    func lateResultAfterEscape() async {
        h.loaded()
        h.gesture(.command); h.emit("recording"); h.control("stop"); h.audio()
        let id = h.transcribeID
        h.gesture(.escape)
        h.result(id, "Open T3"); await h.settle()
        #expect(h.commands("paste").isEmpty)
        #expect(h.system.opened.isEmpty)
        #expect(h.c.loaded == "cohere-transcribe")
    }

    // MARK: Beyond warmup.test.tsx: prints, the early overlay, the deadline

    @Test("no rule matched the words: the closest calibrated target by sound runs")
    func printsMatch() async {
        h.loaded(); h.gesture(.command); h.emit("recording"); h.control("stop"); h.audio()
        let id = h.transcribeID
        h.result(id, "Korn", ["prints": ["target": "room-orbit", "distance": 0.12, "seconds": 0.001]]); await h.settle()
        #expect(h.system.rooms == ["Orbit"])
        #expect(h.commands("paste").isEmpty)
        #expect(h.run(id)?.decisions.contains { $0.purpose == "audio_fingerprint" && $0.reason == "Close enough to a calibrated target" } == true)
    }

    @Test("a calibrated sound never bypasses the narration and quotation guard")
    func printsRespectNonActionGuard() async {
        h.loaded(); h.gesture(.command); h.emit("recording"); h.control("stop"); h.audio()
        let text = "Type \"open T3\""
        h.result(h.transcribeID, text, ["prints": ["target": "room-orbit", "distance": 0.01]])
        await h.settle()
        #expect(h.system.rooms.isEmpty && h.system.opened.isEmpty)
        #expect(h.commands("paste").first?["text"]?.string == text)
    }

    @Test("a print too far away is dictation")
    func printsTooFar() async {
        h.loaded(); h.gesture(.command); h.emit("recording"); h.control("stop"); h.audio()
        h.result(h.transcribeID, "Cloud", ["prints": ["target": "room-orbit", "distance": 0.3]]); await h.settle()
        #expect(h.system.rooms.isEmpty)
        #expect(h.commands("paste").first?["text"]?.string == "Cloud")
    }

    @Test("the waveform goes when the last step starts, before the app confirms it")
    func earlyComplete() async {
        h.channel.navigationOutcome = nil
        let id = h.hotkeyResult("Open T3"); await h.settle()
        #expect(h.feedback().last == "complete")
        #expect(h.c.status == .transcribing)
        h.emit("navigationPositioned", ["requestId": .string("\(id):0"), "status": "success", "code": "app_focused", "message": "Verified"]); await h.settle()
        #expect(h.c.status == .ready)
        #expect(h.feedback().filter { $0 == "complete" }.count == 1)
    }

    @Test("a step without an answer times out after 12 seconds and is never pasted")
    func verificationTimeout() async {
        h.channel.navigationOutcome = nil
        let id = h.hotkeyResult("Quit T3"); await h.settle()
        h.clock.advance(12); await h.settle()
        #expect(h.run(id)?.status == .failed)
        #expect(h.run(id)?.steps.first?.outcome?.code == "verification_timeout")
        #expect(h.commands("cancelNavigationWindow").contains { $0["requestId"]?.string == "\(id):0" })
        #expect(h.commands("paste").isEmpty)
        #expect(h.c.status == .ready)
    }

    @Test("a command run's history records every step, its contract and the decisions")
    func historyRecord() async {
        let id = h.hotkeyResult("Open T3 Code and open its browser", context: ["appId": "com.apple.Notes", "appName": "Notes"]); await h.settle()
        let run = h.run(id)
        #expect(run?.steps.map(\.status) == [.completed, .completed])
        #expect(run?.steps.first?.contract?.version == Contracts.version)
        #expect(run?.decisions.map(\.purpose) == ["speech_recognition", "routine_title_ranking", "routine_compatibility", "typed_plan"])
        #expect(run?.context.appName == "Notes")
        #expect(h.voice.activeRun == nil)
    }
}
