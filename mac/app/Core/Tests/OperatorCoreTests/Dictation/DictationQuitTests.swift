import Testing
@testable import OperatorCore

@MainActor struct DictationQuitTests {
    @Test func idleAndShortRecordingsFinishOnceAndRejectNewWork() {
        for recording in [false, true] {
            let h = Harness()
            h.loaded()
            if recording { h.control("start"); h.emit("recording") }
            var completions = 0
            h.c.prepareToQuit { completions += 1 }
            h.c.prepareToQuit { completions += 1 }
            h.c.gesture(.double)
            #expect(completions == 1)
            #expect(h.c.isQuitting)
            #expect(h.c.control(.start).code == 503)
            #expect(h.commands("record").count == (recording ? 1 : 0))
            #expect(h.commands("cancel").count == (recording ? 1 : 0))
            h.audio(); h.result(h.recordID, "Late cancelled result")
            #expect(h.runs.runs.isEmpty)
        }
    }

    @Test func longRecordingIsSavedBeforeCompletionWithoutPasteOrReturn() {
        let h = Harness()
        h.loaded(); h.control("start", paste: true); h.emit("recording")
        h.clock.advance(21)
        var completions = 0
        h.c.prepareToQuit { completions += 1 }
        #expect(completions == 0)
        #expect(h.commands("cancel").isEmpty)
        #expect(h.commands("stop").count == 1)
        h.audio()
        #expect(completions == 0)
        h.result(h.recordID, "Keep these words")
        #expect(h.runs.runs.first?.text == "Keep these words")
        #expect(h.commands("paste").isEmpty)
        #expect(h.keys.returns == 0)
        #expect(completions == 1)
    }

    @Test func inFlightTranscriptAndQueuedAudioAreNotCancelled() {
        for loaded in [false, true] {
            let h = Harness()
            if loaded { h.loaded() }
            h.control("start", paste: true); h.emit("recording"); h.control("stop"); h.audio()
            var done = false
            h.c.prepareToQuit { done = true }
            #expect(!done)
            if !loaded { h.loaded() }
            h.result(h.recordID, "In flight")
            #expect(h.runs.runs.first?.text == "In flight")
            #expect(done)
            #expect(h.commands("paste").isEmpty)
        }
    }

    @Test func alreadySavedPasteIsCancelledWithoutLosingHistory() {
        let h = Harness()
        h.loaded(); h.control("start", paste: true); h.emit("recording"); h.control("stop"); h.audio()
        h.result(h.recordID, "Saved before paste")
        var done = false
        h.c.prepareToQuit { done = true }
        #expect(done)
        #expect(h.commands("cancelPaste").count == 1)
        #expect(h.runs.runs.first?.text == "Saved before paste")
        #expect(h.runs.runs.first?.delivery == .notPasted)
    }
}
