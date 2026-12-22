import Foundation
import Testing
@testable import OperatorCore

@Suite("Overlay state machine")
struct OverlayMachineTests {
    @Test func showingCountsPresentationsAndClearsLevels() {
        var machine = OverlayMachine()
        #expect(machine.feedback("arming", now: 0) == .changed(shown: true))
        #expect(machine.feedback("recording", now: 0.1) == .changed(shown: false))
        #expect(machine.state.presentation == 1)
        let revision = machine.state.revision
        #expect(machine.level(0.4, bands: [0.2]) == .level)
        #expect(machine.state.level == 0.4 && machine.state.revision == revision)
        _ = machine.feedback("recording", now: 0.2)
        #expect(machine.state.level == 0 && machine.state.bands.isEmpty)
        _ = machine.feedback("cancelled", now: 0.3)
        #expect(machine.state.phase == .hidden)
        #expect(machine.feedback("loading", now: 0.4) == .changed(shown: true))
        #expect(machine.state.presentation == 2)
    }

    @Test func completeWaitsForTheMinimumProcessingTime() {
        var machine = OverlayMachine()
        _ = machine.feedback("transcribing", now: 10)
        guard case .hideLater(let delay, let generation) = machine.feedback("complete", now: 10.1) else {
            Issue.record("complete hid at once"); return
        }
        #expect(abs(delay - 0.15) < 1e-9)
        #expect(machine.state.phase == .transcribing)
        #expect(machine.hide(generation: generation, now: 10.25) == .changed(shown: false))
        #expect(machine.state.phase == .hidden)
    }

    @Test func completeAfterTheMinimumHidesAtOnce() {
        var machine = OverlayMachine()
        _ = machine.feedback("transcribing", now: 0)
        #expect(machine.feedback("complete", now: 0.3) == .changed(shown: false))
        #expect(machine.state.phase == .hidden)
        // Without processing (a command, an error), complete hides at once too.
        _ = machine.feedback("recording", now: 1)
        _ = machine.feedback("complete", now: 1.01)
        #expect(machine.state.phase == .hidden)
    }

    @Test func aStaleHideNeverHidesANewerRecording() {
        var machine = OverlayMachine()
        _ = machine.feedback("transcribing", now: 0)
        guard case .hideLater(_, let generation) = machine.feedback("complete", now: 0.05) else { Issue.record("no deferral"); return }
        _ = machine.feedback("arming", now: 0.1)
        #expect(machine.hide(generation: generation, now: 0.3) == .none)
        #expect(machine.state.phase == .arming)
    }

    @Test func levelsAndWordsOnlyWhileRecording() {
        var machine = OverlayMachine()
        #expect(machine.level(0.5, bands: []) == .none)
        #expect(machine.streamText("words") == .none)
        _ = machine.feedback("recording", now: 0)
        #expect(machine.streamText("  ") == .none)
        #expect(machine.streamText("Hello") == .changed(shown: false))
        #expect(machine.streamText("Hello") == .none)
        #expect(machine.state.size == (420, 128))
        _ = machine.feedback("transcribing", now: 1)
        #expect(machine.state.text.isEmpty)
        #expect(machine.state.size == (148, 68))
        #expect(machine.level(0.5, bands: []) == .none)
    }

    @Test func unknownPhasesHide() {
        var machine = OverlayMachine()
        _ = machine.feedback("recording", now: 0)
        _ = machine.feedback("error", now: 1)
        #expect(machine.state.phase == .hidden)
        _ = machine.feedback("recording", now: 2)
        _ = machine.feedback("nonsense", now: 3)
        #expect(machine.state.phase == .hidden)
        #expect(machine.state.revision == 4 && machine.state.generation == 4)
    }
}

@Suite("Dictation rules")
struct DictationRulesTests {
    @Test func runCleanupKeepsWhatTheRunStores() {
        #expect(DictationRules.runCleanup(["model": "qwen35-4b", "status": "skipped"]) == nil)
        #expect(DictationRules.runCleanup(["model": "qwen35-4b", "status": "cleaned"]) == nil)
        #expect(DictationRules.runCleanup(["status": "kept"]) == nil)
        let stored = DictationRules.runCleanup(["model": "qwen35-4b", "status": "cleaned", "seconds": 0.9, "stopSeconds": 0.52, "original": "a b", "stopStatus": "timeout"])
        #expect(stored == ["model": "qwen35-4b", "status": "cleaned", "seconds": 0.9, "stopSeconds": 0.52, "original": "a b", "stopStatus": "timeout"])
        // The model's edits are kept when they have from and to; unchanged results keep none.
        let edited = DictationRules.runCleanup(["model": "qwen35-4b", "status": "cleaned", "original": "Use gwen in orbit.",
            "edits": [["from": "gwen", "to": "Qwen", "scope": "global"], ["from": "orbit", "to": "Orbit", "scope": "elsewhere"], ["from": "bad"]]])
        #expect(edited?["edits"] == [["from": "gwen", "to": "Qwen", "scope": "global"], ["from": "orbit", "to": "Orbit"]])
        #expect(DictationRules.runCleanup(["model": "qwen35-4b", "status": "unchanged", "edits": [["from": "a", "to": "b"]]])?["edits"] == nil)
        // Qwen's Dictionary decisions, replaced and kept, also when nothing changed.
        let decided = DictationRules.runCleanup(["model": "qwen35-4b", "status": "unchanged", "decisions": [["heard": "Gwen"], ["heard": "D3 code", "chosen": "T3 Code"], ["chosen": "x"]]])
        #expect(decided?["decisions"] == [["heard": "Gwen"], ["heard": "D3 code", "chosen": "T3 Code"]])
        // Whisper's alternatives the cleaned text uses.
        let alternatives = DictationRules.runCleanup(["model": "qwen35-4b", "status": "cleaned", "original": "a simple cute listener",
            "alternatives": ["offered": [["heard": "cute", "options": ["queue"]]], "applied": [["heard": "cute", "chosen": "queue"]]]])
        #expect(alternatives?["alternatives"] == [["heard": "cute", "chosen": "queue"]])
        #expect(DictationRules.alternativeCounts(["status": "cleaned", "alternatives": ["offered": [["heard": "cute"]], "applied": [["heard": "cute", "chosen": "queue"]]]]) == (true, true))
        let timeout = DictationRules.runCleanup(["model": "qwen35-4b", "status": "timeout", "original": "Use Quen. Still waiting.",
            "edits": [["from": "Quen", "to": "Qwen"]], "alternatives": ["applied": [["heard": "Quen", "chosen": "Qwen"]]]])
        #expect(timeout?["original"] == "Use Quen. Still waiting.")
        #expect(timeout?["edits"] == [["from": "Quen", "to": "Qwen"]])
        #expect(timeout?["alternatives"] == [["heard": "Quen", "chosen": "Qwen"]])
        #expect(DictationRules.alternativeCounts(["status": "timeout", "alternatives": ["applied": [["heard": "Quen", "chosen": "Qwen"]]]]) == (false, true))
        #expect(DictationRules.alternativeCounts(["status": "kept", "alternatives": ["applied": [["heard": "cute", "chosen": "queue"]]]]) == (false, false))
    }

    @Test func recordingPlaceNeverNamesOperator() {
        let product = DictationProduct.standard
        #expect(DictationRules.recordingPlace(["appId": "com.nckrtl.operator.dev", "appName": "Operator Dev"], product: product).appId == nil)
        let place = DictationRules.recordingPlace(["appId": "com.google.Chrome", "appName": "Chrome", "browser": true, "pageTitle": "  Pull request #12  "], product: product)
        #expect(place.appId == "com.google.Chrome" && place.appName == "Chrome" && place.place == "Pull request #12")
        #expect(DictationRules.recordingPlace(["appId": "com.apple.mail", "pageTitle": "Inbox"], product: product).place == nil)
    }

    @Test func isoStringsAreJavaScripts() {
        #expect(DictationRules.isoString(Date(timeIntervalSince1970: 1_791_138_735.25)) == "2026-10-04T18:32:15.250Z")
    }
}
