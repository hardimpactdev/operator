// Checks operator-native's correction watcher (native/Sources/OperatorNative/CorrectionWatcher.swift)
// without Accessibility: the word comparison, and the watch over a scripted text field and clock.
//   See scripts/test.sh for the swiftc command.
import ApplicationServices
import Foundation

/// A text field, its app and a clock the test moves by hand.
final class Field {
    let element = AXUIElementCreateApplication(101)
    var text: String
    var focused: AXUIElement? = AXUIElementCreateApplication(101)
    var frontmost: pid_t? = 7
    var secureInput = false
    var secureField: Bool? = false
    var readable = true
    /// Every range asked for.
    var reads: [CFRange] = []
    /// Reads made while the guards should have refused.
    var guardChecks = 0
    var reports: [(CorrectionRequest, Correction)] = []
    private var now = 0.0
    private var steps: [(due: Double, run: () -> Void)] = []
    private(set) var watcher: CorrectionWatcher!

    init(_ text: String) {
        self.text = text
        watcher = CorrectionWatcher(
            probe: CorrectionProbe(
                secureInput: { self.guardChecks += 1; return self.secureInput },
                frontmostPID: { self.frontmost },
                focused: { _ in self.focused },
                isSecureField: { _ in self.secureField },
                length: { _ in self.text.utf16.count },
                string: { _, range in
                    self.reads.append(range)
                    guard self.readable else { return nil }
                    let units = Array(self.text.utf16)
                    return String(decoding: units[range.location..<(range.location + range.length)], as: UTF16.self)
                }),
            schedule: { self.steps.append((self.now + $0, $1)) },
            report: { self.reports.append(($0, $1)) })
    }

    func advance(to time: Double) {
        while let index = steps.indices.filter({ steps[$0].due <= time }).min(by: { steps[$0].due < steps[$1].due }) {
            let step = steps.remove(at: index)
            now = max(now, step.due)
            step.run()
        }
        now = time
    }

    /// Pastes `text` between `before` and `after`, and starts the watch.
    static func pasted(_ text: String, before: String = "", after: String = "", app: String = "com.apple.Notes") -> Field {
        let field = Field(before + text + after)
        field.watcher.prepare(CorrectionRequest(requestId: "r1", text: text, pid: 7, appId: app, appName: "Notes"))
        field.watcher.arm(requestId: "r1", element: field.element, start: before.utf16.count)
        return field
    }

    var pairs: [String] { reports.map { "\($0.1.pasted)>\($0.1.edited)" } }
}

@main
struct CorrectionWatcherTests {
    /// The change found when only the pasted text and what follows it are given.
    static func change(_ pasted: String, _ edited: String, typedAfter: String = "") -> String? {
        CorrectionWatcher.correction(pasted: pasted, field: edited + typedAfter, end: edited.utf16.count + typedAfter.utf16.count)
            .map { "\($0.pasted)>\($0.edited)" }
    }

    static func expect(_ value: String?, _ wanted: String?, line: Int = #line) {
        precondition(value == wanted, "line \(line): got \(value ?? "nil"), wanted \(wanted ?? "nil")")
    }

    static func comparison() {
        // One word, at the start, in the middle, at the end, and as the whole paste.
        expect(change("Ask Quen about it.", "Ask Qwen about it."), "Quen>Qwen")
        expect(change("Hauser called.", "Hauzer called."), "Hauser>Hauzer")
        expect(change("Ask Quen", "Ask Qwen"), "Quen>Qwen")
        expect(change("Quen", "Qwen"), "Quen>Qwen")
        expect(change(" Ask Quen. ", " Ask Qwen. "), "Quen>Qwen")
        // Two words, split and merged words.
        expect(change("Ask Mark Hauser today", "Ask Marc Hauzer today"), "Mark Hauser>Marc Hauzer")
        expect(change("Open design kit now", "Open DesignKit now"), "design kit>DesignKit")
        expect(change("Open mailwind now", "Open Tail Wind now"), "mailwind>Tail Wind")
        // Only the case.
        expect(change("Use openai here", "Use OpenAI here"), "openai>OpenAI")
        expect(change("Push to github.", "Push to GitHub."), "github>GitHub")
        expect(change("Use open ai here", "Use OpenAI here"), "open ai>OpenAI")
        // Accents, emoji and a word that occurs twice.
        expect(change("👍 Ask Zoe now", "👍 Ask Zoë now"), "Zoe>Zoë")
        expect(change("Quen or Quen now", "Quen or Qwen now"), "Quen>Qwen")
        // Typing on after the paste is not part of the change.
        expect(change("Ask Quen.", "Ask Qwen.", typedAfter: " And then more."), "Quen>Qwen")
        expect(change("Ask Quen", "Ask Qwen", typedAfter: " now"), nil)
        // Nothing changed, or only text around the words.
        expect(change("Ask Quen now", "Ask Quen now"), nil)
        expect(change("Ask Quen", "Ask Quen", typedAfter: " now"), nil)
        expect(change("Ask Quen.", "Ask Quen!"), nil)
        // Added or removed words, more than two words, two places, and other words.
        expect(change("Ask Quen now", "Ask the Quen now"), nil)
        expect(change("Ask the Quen now", "Ask Quen now"), nil)
        expect(change("Ask Kubernetis now", "Ask the Kubernetes now"), nil)
        expect(change("Ask Quen about it today", "Tell Qwen of it today"), nil)
        expect(change("one two three four", "uno dos tres four"), nil)
        expect(change("Quen met Hauser now", "Qwen met Hauzer now"), nil)
        expect(change("yes", "no"), nil)
        expect(change("Please ask Quen", "Please tell Qwen"), nil)
        expect(change("Send it on Monday", "Send it on Wednesday afternoon"), nil)
        expect(change("Ask Quen now", ""), nil)
        // The word goes on past what was pasted.
        expect(change("Ask Quen no", "Ask Qwen nowadays"), nil)
        precondition(CorrectionWatcher.units("a\u{A0}b\u{2028}c") == Array("a b\nc".utf16))
    }

    static func watching() {
        // Fixed before the first checkpoint: reported after the second equal read, once.
        let long = String(repeating: "x", count: 100)
        var field = Field.pasted("Ask Quen now", before: long + " ", after: " " + long)
        precondition(field.reads.isEmpty, "arming reads nothing")
        field.advance(to: 1)
        precondition(field.reads.count == 1)
        field.text = field.text.replacingOccurrences(of: "Quen", with: "Qwen")
        field.advance(to: 4.1)
        precondition(field.reports.isEmpty, "waits for the stable read")
        field.advance(to: 4.3)
        precondition(field.pairs == ["Quen>Qwen"] && !field.watcher.isWatching)
        let request = field.reports[0].0
        precondition(request.requestId == "r1" && request.appId == "com.apple.Notes" && request.appName == "Notes")
        field.advance(to: 60)
        precondition(field.reports.count == 1 && field.reads.count == 3, "stops after reporting")
        // Never more than 40 units on either side of the paste.
        precondition(field.reads.allSatisfy { $0.location == 61 && $0.location + $0.length == 101 + 12 + 40 })
        // The guards run before each of the two reads (length and text).
        precondition(field.guardChecks == 6)

        // Half-typed at the first checkpoint: only the finished word counts.
        field = Field.pasted("Ask Quen now")
        field.advance(to: 2.9); field.text = "Ask Qw now"
        field.advance(to: 3.5); field.text = "Ask Qwen now"
        field.advance(to: 6.9)
        precondition(field.reports.isEmpty)
        field.advance(to: 8.3)
        precondition(field.pairs == ["Quen>Qwen"])

        // Fixed late: the last checkpoint and its second read.
        field = Field.pasted("Ask Quen now")
        field.advance(to: 11); field.text = "Ask Qwen now"
        field.advance(to: 13.3)
        precondition(field.pairs == ["Quen>Qwen"])

        // Untouched: ends after the last checkpoint.
        field = Field.pasted("Ask Quen now")
        field.advance(to: 60)
        precondition(field.reports.isEmpty && !field.watcher.isWatching && field.reads.count == 4)

        // Edits outside the pasted text.
        field = Field.pasted("Quen", before: "Tell teh ", after: " and Hauser")
        field.advance(to: 1); field.text = "Tell the Quen and Hauser"
        field.advance(to: 60)
        precondition(field.reports.isEmpty, "an edit before the paste")
        field = Field.pasted("Quen", before: "Tell teh ", after: " and Hauser")
        field.advance(to: 1); field.text = "Tell teh Quen and Hauzer"
        field.advance(to: 60)
        precondition(field.reports.isEmpty, "an edit after the paste")
        // Text that moved the paste: what stands there now is not compared.
        field = Field.pasted("Quen", before: "a ")
        field.advance(to: 1); field.text = " Quen"
        field.advance(to: 60)
        precondition(field.reports.isEmpty)

        // A rewrite.
        field = Field.pasted("Ask Quen about it")
        field.advance(to: 1); field.text = "Could you please tell Qwen"
        field.advance(to: 60)
        precondition(field.reports.isEmpty)

        // The app changed the pasted text itself, or the message was sent.
        field = Field.pasted("Ask Quen now")
        field.text = "Ask Qwen now"
        field.advance(to: 60)
        precondition(field.reports.isEmpty && field.reads.count == 1)
        field = Field.pasted("Ask Quen now")
        field.advance(to: 1); field.text = ""
        field.advance(to: 60)
        precondition(field.reports.isEmpty && field.reads.count == 1 && !field.watcher.isWatching)
    }

    static func guards() {
        /// Fixes the word, then changes one condition before the first checkpoint or the second read.
        func stopped(_ name: String, _ change: (Field) -> Void) {
            for (time, reads) in [(1.0, 1), (3.5, 2)] {
                let field = Field.pasted("Ask Quen now")
                field.advance(to: 0.5); field.text = "Ask Qwen now"
                field.advance(to: time)
                change(field)
                field.advance(to: 60)
                precondition(field.reports.isEmpty, "\(name): reported")
                precondition(field.reads.count == reads, "\(name): read the field \(field.reads.count) times")
                precondition(!field.watcher.isWatching, "\(name): still watching")
            }
        }
        let other = AXUIElementCreateApplication(102)
        stopped("another field of the same app") { $0.focused = other }
        stopped("nothing focused") { $0.focused = nil }
        stopped("another app") { $0.frontmost = 8 }
        stopped("no frontmost app") { $0.frontmost = nil }
        stopped("secure input") { $0.secureInput = true }
        stopped("a secure field") { $0.secureField = true }
        stopped("a field that does not say") { $0.secureField = nil }
        stopped("cancelCorrectionWatch or a new recording") { $0.watcher.cancel() }
        stopped("a new paste") {
            $0.watcher.prepare(CorrectionRequest(requestId: "r2", text: "Next", pid: 7, appId: "com.apple.Notes", appName: "Notes"))
        }

        // Coming back to the field does not start it again.
        var field = Field.pasted("Ask Quen now")
        field.advance(to: 1); field.focused = other; field.text = "Ask Qwen now"
        field.advance(to: 3.1); field.focused = field.element
        field.advance(to: 60)
        precondition(field.reports.isEmpty)

        // Views that do not answer AXStringForRange.
        field = Field.pasted("Ask Quen now")
        field.readable = false
        field.advance(to: 60)
        precondition(field.reports.isEmpty && field.reads.count == 1)

        // Terminals and Operator itself.
        for app in ["com.apple.Terminal", "com.mitchellh.ghostty", "com.googlecode.iterm2", ProductIdentity.bundleID] {
            field = Field.pasted("Ask Quen now", app: app)
            precondition(!field.watcher.isWatching)
            field.advance(to: 60)
            precondition(field.guardChecks == 0 && field.reads.isEmpty, "\(app) is skipped")
        }

        // Only the prepared paste can be watched; a failed paste or an unknown position cannot.
        field = Field("Ask Quen now")
        let request = CorrectionRequest(requestId: "r1", text: "Ask Quen now", pid: 7, appId: "com.apple.Notes", appName: "Notes")
        field.watcher.arm(requestId: "r1", element: field.element, start: 0)
        precondition(!field.watcher.isWatching)
        field.watcher.prepare(request)
        field.watcher.arm(requestId: "r0", element: field.element, start: 0)
        precondition(!field.watcher.isWatching)
        field.watcher.discard(requestId: "r1")
        field.watcher.arm(requestId: "r1", element: field.element, start: 0)
        precondition(!field.watcher.isWatching)
        field.watcher.prepare(request)
        field.watcher.arm(requestId: "r1", element: field.element, start: nil)
        precondition(!field.watcher.isWatching)
    }

    static func main() {
        // Two references to one element are equal; two elements are not.
        precondition(CFEqual(AXUIElementCreateApplication(101), AXUIElementCreateApplication(101)))
        precondition(!CFEqual(AXUIElementCreateApplication(101), AXUIElementCreateApplication(102)))
        comparison()
        watching()
        guards()
        print("Correction watcher: comparison, checkpoints, same-field and privacy checks passed.")
    }
}
