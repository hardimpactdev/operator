import Foundation
import Testing
import OperatorCore
@testable import OperatorCommands

/// The pages' flows through the coordinator: calibration takes (App.tsx `recordCalibration`,
/// Calibrate.tsx), saved-command runs and Try a command (`testRoutine`, RoutineSettings.tsx),
/// and the history's Save command and Mark wrong (CommandHistory.tsx).
@MainActor
@Suite("Calibration, saved-command runs and Try a command")
struct CommandPagesTests {
    let h = CommandHarness()
    let t3 = "com.t3tools.t3code"

    /// One take: recording, the 3 s stop, the audio and the worker's transcript.
    func take(_ text: String) async {
        await h.settle()
        h.emit("recording")
        h.clock.advance(DictationCoordinator.calibrationSeconds)
        h.audio()
        h.result(h.transcribeID, text)
        await h.settle()
    }

    @Test("a calibration take records with the command path's settings, stops after 3 s and is never routed, pasted or kept")
    func calibrationTake() async throws {
        h.loaded()
        let task = Task { try await h.c.recordCalibration(keepPrint: "room-orbit") }
        await h.settle()
        let record = try #require(h.commands("record").last)
        #expect(record["sounds"]?.bool == true && record["screenContext"]?.bool == false && record["pauseTranscription"]?.bool == false)
        #expect(h.c.message == "Calibrating: say the command after the beep")
        h.emit("recording")
        h.clock.advance(3)
        #expect(h.commands("stop").count == 1)
        h.audio()
        let transcribe = try #require(h.commands("transcribe").last)
        #expect(transcribe["keepPrint"]?.string == "room-orbit")
        #expect(transcribe["matchPrints"] == nil && transcribe["postProcessing"] == nil && transcribe["termFix"] == nil)
        h.result(h.transcribeID, "Korn")
        #expect(try await task.value == "Korn")
        #expect(h.runs.runs.isEmpty)
        #expect(h.commands("paste").isEmpty)
        #expect(h.voice.history.runs.isEmpty)
        #expect(h.c.status == .ready && h.c.message == "Take heard.")
        #expect(h.feedback().last == "complete")
    }

    @Test("Escape ends a calibration take with an error; another recording cannot start meanwhile")
    func calibrationEscape() async {
        h.loaded()
        let task = Task { try await h.c.recordCalibration(keepPrint: "app-com.t3tools.t3code") }
        await h.settle()
        await #expect(throws: CalibrationTakeError.self) { try await h.c.recordCalibration(keepPrint: "room-x") }
        h.emit("recording")
        h.gesture(.escape)
        await #expect(throws: CalibrationTakeError.self) { try await task.value }
        #expect(!h.c.isCalibrating)
    }

    @Test("a calibration session records ten takes after a beep, and Pause keeps the takes so far")
    func calibrationSession() async throws {
        h.loaded()
        let session = try #require(h.voice.calibration(for: .room(slug: "orbit"), name: "Orbit"))
        #expect(session.prompt == "1/10: Say “Orbit”" && session.startTitle == "Start" && session.finishTitle == "Cancel")
        let first = Task { await session.run() }
        await take("Orbit")
        await take("Or bit")
        session.pause()
        await take("orbit.")
        #expect(await first.value == nil)
        #expect(session.heard == ["Orbit", "Or bit", "orbit."])
        #expect(session.startTitle == "Continue")
        let rest = Task { await session.run() }
        for i in 0..<7 { await take("Orbit \(i)") }
        #expect(await rest.value == "Calibrated “Orbit” with 10 takes. Calibrate again to add 10 more.")
        #expect(session.isComplete && session.prompt == "Done")
        #expect(h.commands("transcribe").allSatisfy { $0["keepPrint"]?.string == "room-orbit" })
        #expect(session.finish() == "Kept 10 takes for “Orbit”.")
    }

    /// A finished voice command, saved.
    func savedCommand(_ text: String = "Open T3 and open its browser") async throws -> SavedCommand {
        let id = h.hotkeyResult(text); await h.settle()
        let run = try #require(h.run(id))
        return try h.voice.saveCommand(from: run, title: "Workspace")
    }

    @Test("Save command links the run; saying its name runs it again without a paste")
    func saveAndSayName() async throws {
        let saved = try await savedCommand()
        #expect(h.voice.history.runs.first?.routineId == saved.id)
        #expect(h.voice.saved.items.map(\.title) == ["Workspace"])
        let id = h.hotkeyResult("Workspace"); await h.settle()
        #expect(h.run(id)?.routineId == saved.id)
        #expect(h.run(id)?.status == .completed)
        #expect(h.voice.saved.items.first?.successes == 2)
        #expect(h.commands("paste").isEmpty)
    }

    @Test("Run on a saved command executes it as a test with the processing overlay, and counts it")
    func runSaved() async throws {
        let saved = try await savedCommand()
        let before = h.commands("feedback").count
        var activity = 0
        h.voice.onActivity = { activity += 1 }
        try await h.voice.run(saved, context: CommandContext())
        await h.settle()
        let test = try #require(h.voice.history.runs.first)
        #expect(test.source == .test && test.status == .completed && test.routineId == saved.id)
        #expect(Array(h.feedback().dropFirst(before)) == ["transcribing", "complete"])
        #expect(h.c.status == .ready && h.c.message == "2 steps verified")
        #expect(h.voice.saved.items.first?.successes == 2)
        #expect(activity == 1)
    }

    @Test("Run refuses while a recording is active, and Escape cancels a running test")
    func runRefusedAndCancelled() async throws {
        let saved = try await savedCommand()
        h.gesture(.double)
        await #expect(throws: CommandError("Finish the active recording or command first")) { try await h.voice.run(saved, context: CommandContext()) }
        h.gesture(.escape); h.emit("cancelled")
        h.channel.navigationOutcome = nil
        let task = Task { try await h.voice.run(saved, context: CommandContext()) }
        await h.settle()
        #expect(h.c.status == .transcribing && h.c.message == "Running command…")
        h.gesture(.escape)
        try await task.value
        #expect(h.voice.history.runs.first?.status == .cancelled)
        #expect(h.c.status == .ready && h.c.message == "Command cancelled")
        #expect(h.feedback().last == "cancelled")
    }

    @Test("Try a command previews the steps without running anything; Run runs the preview")
    func tryCommand() async throws {
        h.loaded()
        let preview = try #require(await h.voice.preview("Open T3 and open its browser", context: CommandContext()))
        #expect(preview.status == .preview && preview.message == "Preview only; nothing ran")
        #expect(preview.plan?.steps.map { StepView.describe($0, appName: { $0 == "com.t3tools.t3code" ? "T3 Code" : $0 }) }
                == ["Open T3 Code", "Show the integrated browser in the same app"])
        #expect(h.commands("positionNavigationWindow").isEmpty && h.system.opened.isEmpty)
        try await h.voice.runPreview(preview)
        let ran = try #require(h.voice.history.runs.first)
        #expect(ran.source == .test && ran.planSourceRunId == preview.id && ran.status == .completed)
        #expect(ran.decisions.allSatisfy { $0.invocation != true })
        let none = try #require(await h.voice.preview("Hello there", context: CommandContext()))
        #expect(none.status == .rejected && none.message == "Operator can’t do this as one command")
    }

    @Test("Cancel while Try a command plans records it as cancelled")
    func cancelPreview() async {
        h.system.holds = true
        let task = Task { await h.voice.preview("Open T3", context: CommandContext()) }
        await h.settle()
        h.voice.cancelPreview()
        h.system.release()
        #expect(await task.value == nil)
        #expect(h.voice.history.runs.first?.status == .cancelled)
        #expect(h.voice.history.runs.first?.message == "Preview cancelled; nothing ran")
    }

    @Test("Mark wrong records the correction and suspends the saved command")
    func markWrong() async throws {
        let saved = try await savedCommand()
        let run = try #require(h.voice.history.runs.first { $0.routineId == saved.id })
        h.voice.markWrong(run)
        #expect(h.voice.history.run(id: run.id)?.correction == "User marked interpretation incorrect")
        #expect(h.voice.saved.items.first?.corrected == true && h.voice.saved.items.first?.enabled == false)
        #expect(h.voice.saved.items.first?.stateText == "Marked wrong · edit and run to reuse")
    }

    @Test("the inventory applies your triggers, and What you can say lists them")
    func inventoryPhrases() async throws {
        try h.voice.triggers.add(name: "Orbit work", phrases: "", action: .room(slug: "orbit"))
        await h.voice.inventoryModel.load(refresh: true)
        let model = h.voice.inventoryModel
        #expect(model.summary == "1 apps · 1 rooms · 2 displays")
        #expect(model.inventory?.rooms?.first?.learned == ["Orbit work"])
        try h.voice.triggers.add(name: "Code", phrases: "Coding", action: .app(appId: t3))
        #expect(model.inventory?.apps.first?.aliases == ["T3", "D3", "T3 Code", "D3 Code", "Code", "Coding"])
        let phrases = model.phrases(triggers: h.voice.triggers.items, saved: h.voice.saved.items)
        #expect(phrases.first == CommandPhrase(say: "Orbit work", does: "Switches to Orbit (room)"))
        #expect(phrases.contains { $0.say == "The other screen" })
        #expect(phrases.filter { $0.matches("xdr") }.count == 1)
        let id = h.hotkeyResult("Coding"); await h.settle()
        #expect(h.run(id)?.status == .completed && h.system.opened == [t3])
    }

    @Test("commands.json keeps the three keys as the Tauri app's JSON text")
    func storageFormat() async throws {
        let store = StateStore(folder: FileManager.default.temporaryDirectory.appending(path: "operator-commands-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: store.folder) }
        let storage = CommandStorage(store: store)
        let triggers = TriggersModel(storage: storage)
        try triggers.add(name: "T3 DLF", phrases: "D3 DLF", action: .link(url: "t3code://thread/dlf"))
        let history = CommandHistoryModel(storage: storage)
        history.save(CommandRun(id: "a", request: "Open T3", context: CommandContext()))
        let state = try #require(store.commands())
        #expect(Set(state.items.keys) == [Triggers.storageKey, CommandHistory.storageKey])
        #expect(state.value(Triggers.storageKey)?.array?.first?["name"]?.string == "T3 DLF")
        #expect(TriggersModel(storage: CommandStorage(store: store)).items == triggers.items)
        #expect(CommandHistoryModel(storage: CommandStorage(store: store)).runs.map(\.id) == ["a"])
    }
    @Test("a saved-command editor submission is atomic when its name is invalid")
    func atomicEditor() async throws {
        let saved = try await savedCommand()
        let original = h.voice.saved.items
        let text = SavedCommandsModel.editorText(saved)
        let changed = Plan(steps: [.activateApp(.app(t3))]).json.compact
        #expect(throws: CommandError.self) {
            try h.voice.saved.edit(id: saved.id, title: "", planJSON: changed, parametersJSON: text.parameters)
        }
        #expect(h.voice.saved.items == original)
        try h.voice.saved.edit(id: saved.id, title: "Open workspace", planJSON: changed, parametersJSON: text.parameters)
        #expect(h.voice.saved.items.first?.title == "Open workspace")
        #expect(h.voice.saved.items.first?.needsRun == true)
        #expect(h.voice.saved.items.first?.enabled == false)
    }

    @Test("a failed trigger delete keeps the item and exposes the storage error")
    func failedTriggerDelete() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "command-write-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = TriggersModel(storage: CommandStorage(store: StateStore(folder: folder)))
        let trigger = try model.add(name: "Docs", phrases: "", action: .link(url: "https://example.com"))
        // A file in place of the storage directory makes the next atomic write fail.
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        model.delete(id: trigger.id)
        #expect(model.items == [trigger])
        #expect(model.saveError != nil)
    }

}
