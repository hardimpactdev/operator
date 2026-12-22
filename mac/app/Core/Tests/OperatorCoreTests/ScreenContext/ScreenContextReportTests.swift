import Testing
@testable import OperatorCore

/// Settings → Screen context: the worker's report and the footer's status (App.tsx `contextStatus`).
struct ScreenContextReportTests {
    let full: HelperJSON = ["tokens": 7, "promptTokens": 31, "reason": "ok", "text": "DesignKit Orbit Vault",
                            "prompt": "Operator, DesignKit, Orbit, Vault", "source": "Screenshot OCR, nearest to caret",
                            "capturedText": "Orbit gateway\nDesignKit tokens"]

    @Test func reads_the_workers_report() throws {
        let report = try #require(ScreenContextReport(full))
        #expect(report.tokens == 7 && report.promptTokens == 31)
        #expect(report.hasPreview)
        #expect(report.sourceDetail == "Source: Screenshot OCR, nearest to caret")
        #expect(report.capturedField == "Orbit gateway\nDesignKit tokens")
        #expect(report.wordsField == "DesignKit Orbit Vault")
        #expect(ScreenContextReport(nil) == nil)
        #expect(ScreenContextReport(.string("x")) == nil)
    }

    @Test func counts_only_has_no_preview() throws {
        let report = try #require(ScreenContextReport(["tokens": 0, "promptTokens": 0, "reason": "filtered"]))
        #expect(!report.hasPreview)
        #expect(report.sourceDetail == nil)
        #expect(report.capturedField == "No text captured")
        #expect(report.wordsField == "None")
    }

    @Test func the_footer_says_what_the_last_dictation_used() {
        func status(_ tokens: Int, _ reason: String) -> String {
            ScreenContextReport.status(ScreenContextReport(tokens: tokens, promptTokens: tokens * 4, reason: reason))
        }
        #expect(ScreenContextReport.status(nil) == "Nothing captured yet this session.")
        #expect(status(5, "ok") == "Last dictation used 5 screen tokens (20 reference tokens).")
        #expect(status(0, "budget_full") == "Last dictation: screen terms exceeded the screen budget.")
        #expect(status(0, "filtered") == "Last dictation: the screen had no usable words or phrases.")
        #expect(status(0, "rewrite_disabled") == "Last dictation: Sentence rewrite was off.")
        #expect(status(0, "cleanup_unavailable") == "Last dictation: Qwen cleanup was unavailable or off.")
        #expect(ScreenContextTexts.previewTitle == "Last context sent to Qwen")
        #expect(status(0, "silent_audio") == "Last recording had no speech.")
        #expect(status(0, "no_text") == "Last dictation used no screen context.")
        #expect(ScreenContextTexts.footer(on: false, report: nil) == nil)
        #expect(ScreenContextTexts.footer(on: true, report: nil)
                == "Text stays on this Mac and secure fields are skipped. Turn this off for sensitive content. Nothing captured yet this session.")
    }

    @Test @MainActor func the_coordinator_reports_the_matching_results_context() {
        let h = Harness()
        #expect(h.c.screenContextReport == nil)
        h.loaded(); h.control("start"); h.emit("recording"); h.control("stop"); h.audio()
        h.result(h.transcribeID, "Test", ["screenContext": full])
        #expect(h.c.screenContextReport?.tokens == 7)
        #expect(h.c.screenContextReport?.capturedText == "Orbit gateway\nDesignKit tokens")
        // `/status` carries the counts and the source, never the text.
        let status = h.c.statusSnapshot.lastScreenContext
        #expect(status?["capturedText"] == nil && status?["prompt"] == nil && status?["tokens"] == 7)
    }
}
