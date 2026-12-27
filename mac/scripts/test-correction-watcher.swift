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
    var selection = CFRange(location: 0, length: 0)
    /// How often the guards ran.
    var guardChecks = 0
    /// Whether the app sends focus notifications, and who listens.
    var observable = true
    private var listener: ((AXUIElement?) -> Void)?
    private weak var observation: NSObject?
    var isObserved: Bool { observation != nil }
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
                },
                selection: { _ in self.selection },
                observeFocus: { _, changed in
                    guard self.observable else { return nil }
                    self.listener = changed
                    let token = NSObject()
                    self.observation = token
                    return token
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

    /// The user moves to `element`; the app says so.
    func focus(_ element: AXUIElement) {
        focused = element
        if isObserved { listener?(element) }
    }
    /// Another app comes to the front.
    func deactivate() {
        frontmost = 8
        if isObserved { listener?(nil) }
    }

    /// Pastes `text` between `before` and `after`, and starts the watch.
    static func pasted(_ text: String, before: String = "", after: String = "", over replaced: String = "", seen: Bool = true, app: String = "com.apple.Notes") -> Field {
        let field = Field(before + replaced + after)
        let selection = CFRange(location: before.utf16.count, length: replaced.utf16.count)
        // Unseen: the paste landed before the selection could be read.
        field.selection = seen ? selection : CFRange(location: selection.location, length: 0)
        field.watcher.prepare(CorrectionRequest(requestId: "r1", text: text, pid: 7, appId: app, appName: "Notes"))
        field.watcher.noteReplaced(requestId: "r1", element: field.element, selection: selection)
        field.text = before + text + after
        field.selection = CFRange(location: before.utf16.count + text.utf16.count, length: 0)
        field.watcher.arm(requestId: "r1", element: field.element, selection: selection)
        return field
    }

    var pairs: [String] { reports.map { "\($0.1.pasted)>\($0.1.edited)" } }
}

@main
struct CorrectionWatcherTests {
    /// The change found in the pasted span.
    static func change(_ pasted: String, _ edited: String, anchored: Bool = true) -> String? {
        CorrectionWatcher.correction(pasted: pasted, edited: edited, anchored: anchored).map { "\($0.pasted)>\($0.edited)" }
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
        // The span must end as pasted.
        expect(change("Ask Quen.", "Ask Qwen. And then more."), nil)
        expect(change("Ask Quen", "Ask Qwen now"), nil)
        expect(change("Ask Quen ", "Ask Qwen"), nil)
        expect(change("Ask Quen.", "Ask Qwen,"), nil)
        // Typing at an edge of an intact paste, also when it joins a word.
        expect(change("Call 555", "Call 555-0123"), nil)
        expect(change("Ask Jo", "Ask Jo-Anne"), nil)
        expect(change("Anne called", "Joanne called"), "Anne>Joanne")
        expect(change("anne called", "joanne called"), nil)
        // Numbers are never reported.
        expect(change("Call 555.", "Call 555-0123."), nil)
        // Without an unchanged word in the paste: a word next to it, and a closer likeness.
        expect(change("Quen", "Qwen", anchored: false), nil)
        expect(change("Quen.", "Qwen.", anchored: false), nil)
        expect(change("Ask Quen", "Ask Qwen", anchored: false), "Quen>Qwen")
        expect(change("Hi", "OK"), nil)
        expect(change("Kahn", "Conn"), nil)
        expect(change("Ask Kahn", "Ask Conn"), "Kahn>Conn")
        expect(change("Say hi now", "Say ok now"), nil)
        // Nothing changed, or only text around the words.
        expect(change("Ask Quen now", "Ask Quen now"), nil)
        expect(change("Ask Quen", "Ask Quen now"), nil)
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

        // The paste undone in front of a similar word: that word was the user's own all along.
        for (pasted, after) in [("Jon ", "John Smith"), ("Jon, ", "John, Smith"), ("Jon", "John"), ("Ask Quen. ", "Ask Qwen. Then wait")] {
            field = Field.pasted(pasted, before: "Call ", after: after)
            field.advance(to: 1); field.text = "Call " + after
            field.advance(to: 60)
            precondition(field.reports.isEmpty, "undone \(pasted)")
            // And with as much typed elsewhere as makes the lengths agree.
            field = Field.pasted(pasted, before: "Call ", after: after)
            field.advance(to: 1); field.text = "Call " + after + String(repeating: "x", count: pasted.utf16.count + 1)
            field.advance(to: 60)
            precondition(field.reports.isEmpty, "undone \(pasted), then typing")
        }
        // The same place, really corrected.
        field = Field.pasted("Jon ", before: "Call ", after: "John Smith")
        field.advance(to: 1); field.text = "Call Joan John Smith"
        field.advance(to: 60)
        precondition(field.pairs == ["Jon>Joan"])
        // Once a checkpoint saw the paste gone, what is typed there later is not compared.
        for after in ["", "John Smith"] {
            field = Field.pasted("Anne. ", before: "Call ", after: after)
            field.advance(to: 1); field.text = "Call " + after
            field.advance(to: 3.1)
            precondition(!field.watcher.isWatching && !field.isObserved, "ends when the paste is gone")
            let reads = field.reads.count
            field.text = "Call Ann. " + after
            field.advance(to: 60)
            precondition(field.reports.isEmpty && field.reads.count == reads)
        }
        // A paste over a selection: a correction counts, also of a lone word next to other text.
        for (pasted, fixed, selected) in [("Ask Quen now.", "Ask Qwen now.", "someone"), ("Ask Quen now.", "Ask Qwen now.", "Please tell someone about it"),
                                          ("Quen", "Qwen", "Hauser"), ("Ask Quen now.", "Ask Qwen now.", "Ask Quen today"),
                                          // The name was in the old text too, which did not come back.
                                          ("Ask Quen now.", "Ask Qwen now.", "Email Qwen tomorrow."), ("Ask Quen now.", "Ask Qwen now.", "Qwen"),
                                          ("Ask Quen now.", "Ask Qwen now.", "Ask Qwen tomorrow."), ("Ask Quen now.", "Ask Qwen now.", "Now ask Qwen"),
                                          // The old text was only the name, or the start of the new sentence.
                                          ("Quen called today.", "Qwen called today.", "Qwen"), ("Ask Quen now.", "Ask Qwen now.", "Ask Qwen"),
                                          // Dictated again and misheard again.
                                          ("Ask Quen now.", "Ask Qwen now.", "Ask Quen now."),
                                          ("Ask Quen now.", "Ask Qwen now.", long)] {
            field = Field.pasted(pasted, before: "Call ", after: " Smith", over: selected)
            precondition(field.reads.count == 1 && field.reads[0].location == 5
                         && field.reads[0].length == min(selected.utf16.count, pasted.utf16.count + 40), "reads the selection once")
            field.advance(to: 1); field.text = "Call " + fixed + " Smith"
            field.advance(to: 60)
            precondition(field.pairs == ["Quen>Qwen"], "fixed over \(selected)")
        }
        // The same words dictated again: their being there is no undo, whatever the punctuation.
        field = Field.pasted("Ask Quen now.", before: "So ", over: "Ask Quen now")
        field.advance(to: 1); field.text = "So Ask Quen now"
        field.advance(to: 5); field.text = "So Ask Qwen now."
        field.advance(to: 60)
        precondition(field.pairs == ["Quen>Qwen"])
        // Undone, the selected words are back, and the user types on, after the first checkpoint or
        // before it. They were never dictated. When the user retypes words of the paste before any
        // check, the result is the same as a correction, so that is only told after one.
        for (pasted, selected, typed, times) in [("Anne.", "Ann", ".", [3.5, 2.0]), ("Ask Quen now.", "Ask Qwen now", ".", [3.5, 2.0]),
                                                 ("Call Anne back.", "Call Ann", " back.", [3.5]),
                                                 ("Open mailwind now.", "Open Tail Wind", " now.", [3.5])] {
            for time in times {
                field = Field.pasted(pasted, before: "So ", over: selected)
                precondition(field.watcher.isWatching)
                field.advance(to: 1); field.text = "So " + selected
                field.advance(to: time)
                precondition(field.watcher.isWatching == (time < 3), "ends when the selection is back")
                let reads = field.reads.count
                field.text = "So " + selected + typed
                field.advance(to: 60)
                precondition(field.reports.isEmpty, "undone over \(selected), typing at \(time) s")
                precondition(time < 3 || field.reads.count == reads)
            }
        }
        // A selection that could not be read: unchanged words of the paste show that it was not undone.
        for (pasted, fixed, selected) in [("Text Quen now.", "Text Qwen now.", "Call Qwen now."), ("Ask Quen now.", "Ask Qwen now.", "Email Qwen tomorrow."),
                                          ("Quen called today.", "Qwen called today.", "Qwen"), ("Ask Quen now.", "Ask Qwen now.", "Ask someone"),
                                          ("Ask Quen now.", "Ask Qwen now.", long)] {
            for time in [1.0, 5.0] {
                field = Field.pasted(pasted, before: "So ", after: " Bye", over: selected, seen: false)
                field.advance(to: time); field.text = "So " + fixed + " Bye"
                field.advance(to: 60)
                precondition(field.pairs == ["Quen>Qwen"], "fixed over unread \(selected)")
            }
        }
        // Undone, with no word of the paste left.
        for (pasted, selected) in [("Anne.", "Ann"), ("Anne.", "Ann Lee"), ("Quen", "Qwen")] {
            for time in [3.5, 2.0] {
                field = Field.pasted(pasted, before: "So ", over: selected, seen: false)
                field.advance(to: 1); field.text = "So " + selected
                field.advance(to: time)
                precondition(field.watcher.isWatching == (time < 3))
                field.text = "So " + selected + "."
                field.advance(to: 60)
                precondition(field.reports.isEmpty, "undone over unread \(selected), typing at \(time) s")
            }
        }
        // The same with the rest of the selection deleted by hand: no length gives a lone word away.
        field = Field.pasted("Anne.", before: "So ", over: "Ann today", seen: false)
        field.advance(to: 1); field.text = "So Ann."
        field.advance(to: 60)
        precondition(field.reports.isEmpty, "a lone word over an unread selection")
        // Guards hold for the selection too.
        for change in [{ $0.secureInput = true }, { $0.focused = nil }, { $0.secureField = true }, { $0.frontmost = 8 }] as [(Field) -> Void] {
            field = Field("Ann")
            field.selection = CFRange(location: 0, length: 3)
            change(field)
            field.watcher.prepare(CorrectionRequest(requestId: "r1", text: "Anne", pid: 7, appId: "com.apple.Notes", appName: "Notes"))
            field.watcher.noteReplaced(requestId: "r1", element: field.element, selection: field.selection)
            precondition(field.reads.isEmpty)
        }

        // Typed on at the end of an intact paste, before existing text.
        for (pasted, typed) in [("Call 555", "-0123"), ("Ask Jo", "-Anne")] {
            field = Field.pasted(pasted, after: ".")
            field.advance(to: 1); field.text = pasted + typed + "."
            field.advance(to: 60)
            precondition(field.reports.isEmpty, "typed on after \(pasted)")
        }
        // A message sent and the next one typed between two checkpoints, in a composer that is empty
        // or keeps a line break.
        for (sent, next) in [("Hi", "OK"), ("Quen", "Qwen"), ("Thanks!", "Thinks!")] {
            for end in ["", "\n"] {
                field = Field.pasted(sent, after: end)
                field.advance(to: 4); field.text = end
                field.advance(to: 5); field.text = next + end
                field.advance(to: 60)
                precondition(field.reports.isEmpty, "\(next) typed after \(sent) was sent")
            }
        }
        // The same text at a caret is watched.
        field = Field.pasted("Anne.", before: "Call ")
        field.advance(to: 1); field.text = "Call Ann."
        field.advance(to: 60)
        precondition(field.pairs == ["Anne>Ann"])
        // A correction that grows the paste, with a long text after it.
        field = Field.pasted("Ask Hauser", before: long, after: " " + long)
        field.advance(to: 1); field.text = long + "Ask Hauzerheim " + long
        field.advance(to: 60)
        precondition(field.pairs == ["Hauser>Hauzerheim"])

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

        // Away and back wholly between two reads: before the baseline, between checkpoints and
        // before the second read. The fix that follows is not reported.
        var field: Field
        for (time, reads) in [(0.1, 0), (1.0, 1), (4.0, 2), (8.0, 3)] {
            for (name, leave) in [("field", { $0.focus(other) }), ("app", { $0.deactivate() })] as [(String, (Field) -> Void)] {
                field = Field.pasted("Ask Quen now")
                field.advance(to: time)
                precondition(field.isObserved)
                leave(field)
                precondition(!field.watcher.isWatching && !field.isObserved, "another \(name) at \(time) s ends the watch at once")
                field.advance(to: time + 0.2)
                field.frontmost = 7; field.focus(field.element)
                field.text = "Ask Qwen now"
                field.advance(to: 60)
                precondition(field.reports.isEmpty && field.reads.count == reads, "\(name) at \(time) s: \(field.reads.count) reads")
            }
        }
        // Between a first read that saw the fix and its second read.
        field = Field.pasted("Ask Quen now")
        field.advance(to: 1); field.text = "Ask Qwen now"
        field.advance(to: 3.5); field.focus(other); field.focus(field.element)
        field.advance(to: 60)
        precondition(field.reports.isEmpty && field.reads.count == 2)
        // The same field named again is no change.
        field = Field.pasted("Ask Quen now")
        field.advance(to: 1); field.focus(AXUIElementCreateApplication(101)); field.text = "Ask Qwen now"
        field.advance(to: 60)
        precondition(field.pairs == ["Quen>Qwen"] && !field.isObserved)
        // An app whose focus cannot be observed is not watched.
        field = Field("Ask Quen now")
        field.observable = false
        field.watcher.prepare(CorrectionRequest(requestId: "r1", text: "Ask Quen now", pid: 7, appId: "com.apple.Notes", appName: "Notes"))
        field.watcher.arm(requestId: "r1", element: field.element, selection: CFRange(location: 0, length: 0))
        precondition(!field.watcher.isWatching)
        field.advance(to: 60)
        precondition(field.reads.isEmpty && field.guardChecks == 0)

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
        field.watcher.arm(requestId: "r1", element: field.element, selection: CFRange(location: 0, length: 0))
        precondition(!field.watcher.isWatching)
        field.watcher.prepare(request)
        field.watcher.arm(requestId: "r0", element: field.element, selection: CFRange(location: 0, length: 0))
        precondition(!field.watcher.isWatching)
        field.watcher.discard(requestId: "r1")
        field.watcher.arm(requestId: "r1", element: field.element, selection: CFRange(location: 0, length: 0))
        precondition(!field.watcher.isWatching)
        field.watcher.prepare(request)
        field.watcher.arm(requestId: "r1", element: field.element, selection: nil)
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
