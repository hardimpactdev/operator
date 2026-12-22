import Foundation
import Testing
@testable import OperatorCore

@Suite("transcript tooltip: route and cleanup")
struct RunDetailsTests {
    private func json(_ text: String) -> StoredJSON { StoredJSON.parse(text)! }

    @Test("the speech route, as TranscriptList.tsx words it")
    func route() {
        let live = json(#"{"model":"cohere-transcribe","language":"nl","source":"live","detector":"whisper","detected":"nl","probability":0.962,"raw":"nl","rawProbability":0.95,"mass":0.99}"#)
        #expect(AppTexts.routeLine(live, runLanguage: "nl")
                == "Cohere Transcribe · Dutch · detected by Whisper Turbo (96% of Cohere Transcribe's languages, live; raw: Dutch 95%, in-list 99%)")
        let fixed = json(#"{"model":"cohere-transcribe","language":"en","source":"fixed"}"#)
        #expect(AppTexts.routeLine(fixed, runLanguage: nil) == "Cohere Transcribe · English · set in Settings")
        let previous = json(#"{"model":"cohere-transcribe","language":"nl","source":"previous","detector":"whisper","detected":"de","probability":0.41,"attempts":[1,2,3]}"#)
        #expect(AppTexts.routeLine(previous, runLanguage: nil)
                == "Cohere Transcribe · Dutch · previous dictation's language (Whisper Turbo unsure: German 41%, 3 tries)")
        let fallback = json(#"{"model":"cohere-transcribe","language":"en","source":"default","detector":"whisper"}"#)
        #expect(AppTexts.routeLine(fallback, runLanguage: nil)
                == "Cohere Transcribe · English · English (no earlier dictation; Whisper Turbo heard no language)")
        let silent = json(#"{"model":"cohere-transcribe","language":"en","source":"stop","detector":"whisper"}"#)
        #expect(AppTexts.routeLine(silent, runLanguage: nil) == "Cohere Transcribe · no speech to detect")
        let automatic = json(#"{"mode":"automatic","model":"whisper-turbo","language":"auto"}"#)
        #expect(AppTexts.routeLine(automatic, runLanguage: "fr") == "Automatic (old): Whisper large-v3 Turbo, French")
    }

    @Test("post-processing lines, as postProcessing.ts words them")
    func cleanup() {
        let cleaned = json(#"{"model":"qwen35-4b","status":"cleaned","seconds":0.31,"stopSeconds":0.12,"original":"the maine branch","decisions":[{"heard":"D3 code","chosen":"T3 Code"},{"heard":"Gwen"}]}"#)
        #expect(AppTexts.cleanupLines(cleaned) == [
            "Cleaned up (Qwen3.5 4B) · 0.31 s, 0.12 s after stop",
            "Qwen: D3 code → T3 Code, kept Gwen",
            "Original: the maine branch",
        ])
        let unchanged = json(#"{"model":"qwen35-4b","status":"unchanged","seconds":0.2,"stopSeconds":0.2}"#)
        #expect(AppTexts.cleanupLines(unchanged) == ["Checked by Qwen3.5 4B, no changes · 0.20 s after stop"])
        let old = json(#"{"model":"qwen-2b","original":"gwen","edits":[{"from":"gwen","to":"Qwen"},{"from":"um","to":""}],"alternatives":[{"heard":"sim","chosen":"sym"}],"stopStatus":"timeout","seconds":1.5}"#)
        #expect(AppTexts.cleanupLines(old) == [
            "Cleaned up (Qwen3.5 2B) · 1.50 s",
            "Last part not cleaned (Qwen3.5 2B took too long after the stop)",
            "Whisper's alternative: sym (Whisper: sim)",
            "Qwen: gwen → Qwen, um → (removed)",
            "Original: gwen",
        ])
        #expect(AppTexts.cleanupLines(json(#"{"model":"qwen35-4b","status":"timeout"}"#)) == ["Qwen3.5 4B timed out"])
        let timedOut = json(#"{"model":"qwen35-4b","status":"timeout","original":"Use Quen. Still waiting.","edits":[{"from":"Quen","to":"Qwen"}]}"#)
        #expect(AppTexts.cleanupLines(timedOut) == ["Qwen3.5 4B timed out", "Qwen: Quen → Qwen", "Original: Use Quen. Still waiting."])
        #expect(AppTexts.cleanupLines(.string("odd")).isEmpty)
    }

    @Test("the tooltip puts the route after the first line and post-processing last")
    func order() {
        var run = Run(id: "1", text: "Hallo daar", seconds: 0.42, duration: 2.5, language: "nl")
        run.model = "whisper-turbo"
        run.route = json(#"{"model":"cohere-transcribe","language":"nl","source":"fixed"}"#)
        run.server = json(#"{"name":"gpuhost","calls":2,"localCalls":0}"#)
        run.cleanup = json(#"{"model":"qwen35-4b","status":"unchanged","seconds":0.1}"#)
        #expect(AppTexts.runDetails(run) == """
            2 words · 2.5 s of speech · written in 420 ms
            Cohere Transcribe · Dutch · set in Settings
            Models on gpuhost
            Checked by Qwen3.5 4B, no changes · 0.10 s
            """)
    }
}
