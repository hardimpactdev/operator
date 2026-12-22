// The space bar trackpad: the finger's travel (TrackpadMotion), the keyboard's memory of the text
// (TextMemory) and where the cursor goes (TrackpadCursor), against an app that shows its text the
// way iOS does: a window of two sentences around the cursor, answered a moment after each move.
// Run: swiftc Keyboard/TrackpadMotion.swift Keyboard/TextMemory.swift Keyboard/TrackpadCursor.swift scripts/test-trackpad.swift -o /tmp/operator-trackpad-test && /tmp/operator-trackpad-test
import CoreGraphics
import Foundation

var failures = 0
func check(_ condition: Bool, _ message: @autoclosure () -> String) {
    if !condition { failures += 1; print("FAIL: \(message())") }
}

/// An app's text field as a keyboard extension meets it.
final class App {
    var text: [Character]
    var cursor: Int
    /// What the keyboard is shown; it follows the app only at `answer()`.
    private(set) var before = "", after = ""
    var hasText: Bool { !text.isEmpty }
    /// A move that leads out of the text: iOS ignores it whole (seen in the simulator). An app
    /// that goes as far as it can instead must work too.
    static var ignoresOverrun = true

    init(_ text: String, cursor: Int? = nil) {
        self.text = Array(text)
        self.cursor = cursor ?? text.count
        answer()
    }

    /// The app sends its window: the sentence before the cursor's and the cursor's own up to the
    /// cursor; then the rest of that sentence, never past a line break. 300 characters at most.
    func answer() {
        var start = cursor, sentences = 0
        while start > 0, cursor - start < 300 {
            if start < cursor, text[start - 1] == "\n" || (text[start - 1] == " " && start >= 2 && text[start - 2] == ".") {
                sentences += 1
                if sentences == 2 { break }
            }
            start -= 1
        }
        var end = cursor
        while end < text.count, end - cursor < 300, text[end] != "\n" {
            end += 1
            if text[end - 1] == " ", end >= 2, text[end - 2] == "." { break }
        }
        before = String(text[start..<cursor])
        after = String(text[cursor..<end])
    }

    /// The keyboard's one call. The app moves its cursor at once; the keyboard's own picture only
    /// shifts inside the window it had (iOS does the same), until the app answers.
    func adjust(_ offset: Int) {
        let wanted = cursor + offset
        if wanted < 0 || wanted > text.count {
            if !Self.ignoresOverrun { cursor = min(max(wanted, 0), text.count) }
        } else {
            cursor = wanted
        }
        let b = Array(before), a = Array(after)
        let moved = min(max(offset, -b.count), a.count)
        let all = b + a, at = b.count + moved
        before = String(all[..<at])
        after = String(all[at...])
    }
}

/// The keyboard's side: memory, cursor, and the rounds with the app.
struct Keyboard {
    var memory = TextMemory()
    var cursor: TrackpadCursor
    let app: App
    var probesSent = 0

    init(_ app: App, field: TrackpadCursor.Field, typed: Bool = false) {
        self.app = app
        cursor = TrackpadCursor(field: field)
        if typed {
            // The keyboard typed it all into an empty field.
            memory.observe(before: "", after: "", hasText: false)
            memory.insert(String(app.text))
            memory.move(by: app.cursor - app.text.count)
        }
    }

    /// One piece of finger travel, and every round with the app it takes.
    mutating func drag(dx: CGFloat, dy: CGFloat) {
        var travel = CGVector(dx: dx, dy: dy)
        for _ in 0..<40 {
            memory.observe(before: app.before, after: app.after, hasText: app.hasText)
            let offset = cursor.move(dx: travel.dx, dy: travel.dy, in: &memory)
            travel = .zero
            if offset != 0 { app.adjust(offset) }
            if memory.beyond != 0 { probesSent += 1 }
            guard memory.beyond != 0 || offset != 0 else { return }
            app.answer()
            // An unanswered probe: the app had nowhere to go, and the keyboard gives up waiting.
            if memory.beyond != 0, !memory.observe(before: app.before, after: app.after, hasText: app.hasText) { memory.settle() }
        }
        check(false, "the drag did not come to rest")
    }
}

let field = TrackpadCursor.Field(width: 398, fontSize: 17, exact: true)
let probeText = "De eerste alinea is lang genoeg om over meerdere regels te lopen, zodat de cursor ook binnen een alinea omhoog en omlaag kan.\nKort.\nDe derde alinea heeft weer genoeg woorden voor twee of drie regels tekst op dit scherm, denk ik zo."
let truth = TextLines(Array(probeText), field: field, version: 0)
let lineHeight = truth.lineHeight
func place(_ index: Int) -> String { "index \(index) (line \(truth.line(of: index)))" }

@main struct Check {
    static func main() {
        // The finger: Apple's curve (UIKitCore, iOS 26.2) and hold times.
        check(abs(TrackpadMotion.gain(1) - 0.04) < 1e-9 && abs(TrackpadMotion.gain(2) - 0.16) < 1e-9 && abs(TrackpadMotion.gain(5) - 0.64) < 1e-9, "the gain's three pieces")
        check(abs(TrackpadMotion.gain(10) - (0.4096 + 0.2048 * 5).squareRoot()) < 1e-9, "10 pt: the root")
        check(TrackpadMotion.delay(sinceLastKey: 10) == 0.375 && abs(TrackpadMotion.delay(sinceLastKey: 0.2) - 0.775) < 1e-9, "hold times")
        var motion = TrackpadMotion(at: .zero, time: 0)
        let slow = motion.move(to: CGPoint(x: 0.5, y: -0.5), time: 1.0 / 60)
        check(abs(slow.dx - 0.5 * 1.5 * 1.02) < 0.01 && abs(slow.dy + 0.5 * 1.02) < 0.01, "sideways 1.5 times, up and down as the finger: \(slow)")
        var fast = TrackpadMotion(at: .zero, time: 0)
        check(abs(fast.move(to: CGPoint(x: 10, y: 0), time: 1.0 / 60).dx - 10 * 1.5 * 2.197) < 0.05, "10 pt in a frame carries 2.2 times as far")

        check(truth.count == 6, "the probe text makes six lines at 398 pt: \(truth.count)")

        // 1. A text the keyboard typed itself is known whole: no probes, and Apple's rules.
        for (typed, ignores) in [(true, true), (false, true), (false, false)] {
            App.ignoresOverrun = ignores
            let label = typed ? "typed text" : "text the keyboard has not seen\(ignores ? "" : ", app goes as far as it can")"

            // Sideways stops at the end of the text, of a hard line and of a wrapped line.
            var k = Keyboard(App(probeText, cursor: 213), field: field, typed: typed)
            k.drag(dx: 400, dy: 0)
            check(k.app.cursor == 231, "\(label): right past the end of the text stays at its end: \(place(k.app.cursor))")
            k = Keyboard(App(probeText, cursor: 131), field: field, typed: typed)
            k.drag(dx: 150, dy: 0)
            check(k.app.cursor == 131, "\(label): right past the end of Kort. stays there: \(place(k.app.cursor))")
            k = Keyboard(App(probeText, cursor: 132), field: field, typed: typed)
            k.drag(dx: -100, dy: 0)
            check(k.app.cursor == 132, "\(label): left past the start of a paragraph stays there: \(place(k.app.cursor))")
            k = Keyboard(App(probeText, cursor: 25), field: field, typed: typed)
            k.drag(dx: 400, dy: 0)
            check(truth.line(of: k.app.cursor) == 0 && k.app.cursor >= 47, "\(label): right past the end of a wrapped line stays on it: \(place(k.app.cursor))")

            // Sideways travel is the letters' real width, and small moves add up.
            k = Keyboard(App(probeText), field: field, typed: typed)
            for _ in 0..<200 { k.drag(dx: -0.5, dy: 0) }
            let hundred = truth.index(at: truth.x(of: 231, in: 5) - 100, in: 5)
            check(k.app.cursor == hundred, "\(label): 100 pt left in small moves: \(place(k.app.cursor)), wanted \(hundred)")

            // Up and down: half a line height changes the line, and the x stays.
            let from = 228, x = truth.x(of: from, in: 5)
            k = Keyboard(App(probeText, cursor: from), field: field, typed: typed)
            k.drag(dx: 0, dy: -8)
            check(k.app.cursor == from, "\(label): 8 pt up is not yet a line: \(place(k.app.cursor))")
            k.drag(dx: 0, dy: -4)
            check(k.app.cursor == truth.index(at: x, in: 4), "\(label): 12 pt up is one line, same x: \(place(k.app.cursor))")
            k.drag(dx: 0, dy: -20)
            check(k.app.cursor == 131, "\(label): the next line up is the short one, at its end: \(place(k.app.cursor))")
            k.drag(dx: 0, dy: -20)
            check(k.app.cursor == 125, "\(label): then line 2, at its end: \(place(k.app.cursor))")
            k.drag(dx: 0, dy: -40)
            check(k.app.cursor == truth.index(at: x, in: 0), "\(label): two more lines up, back at the x it started with: \(place(k.app.cursor)), wanted \(truth.index(at: x, in: 0))")
            k.drag(dx: 0, dy: -200)
            check(k.app.cursor == truth.index(at: x, in: 0), "\(label): nothing above the first line: \(place(k.app.cursor))")
            // The point stopped at the text's top edge: a line height from there is the next line.
            k.drag(dx: 0, dy: 15)
            check(truth.line(of: k.app.cursor) == 0, "\(label): 15 pt down from the top edge is still the first line: \(place(k.app.cursor))")
            k.drag(dx: 0, dy: 8)
            check(truth.line(of: k.app.cursor) == 1, "\(label): 23 pt is the second, however far the finger went up: \(place(k.app.cursor))")
            k.drag(dx: 0, dy: 400)
            check(k.app.cursor == truth.index(at: x, in: 5), "\(label): down to the last line and no further, x kept: \(place(k.app.cursor))")

            // A drift of the thumb while moving sideways: Apple changes line at 14 pt, not at 8.
            k = Keyboard(App(probeText, cursor: 191), field: field, typed: typed)
            k.drag(dx: 100, dy: -8)
            check(truth.line(of: k.app.cursor) == 5 && k.app.cursor > 191, "\(label): right with 8 pt up stays on the line: \(place(k.app.cursor))")
            k = Keyboard(App(probeText, cursor: 191), field: field, typed: typed)
            k.drag(dx: 100, dy: -14)
            check(truth.line(of: k.app.cursor) == 4, "\(label): right with 14 pt up is a line up: \(place(k.app.cursor))")
            // A line change and sideways travel in one move — and in 60 touch frames — keeps the
            // floating point's x past a short line's end until the point reaches that end.
            k = Keyboard(App(probeText, cursor: 200), field: field, typed: typed)
            k.drag(dx: -60, dy: -40)
            check(k.app.cursor == 131, "\(label): left 60 and up 40 lands at the end of the short line: \(place(k.app.cursor))")
            k = Keyboard(App(probeText, cursor: 200), field: field, typed: typed)
            for _ in 0..<60 { k.drag(dx: -1, dy: -40.0 / 60.0) }
            check(k.app.cursor == 131, "\(label): 60 frames of left 60 and up 40 stays at the end of the short line: \(place(k.app.cursor))")

            // Down, from the middle of a paragraph and across paragraphs.
            let middleX = truth.x(of: 70, in: 1)
            k = Keyboard(App(probeText, cursor: 70), field: field, typed: typed)
            k.drag(dx: 0, dy: 25)
            check(k.app.cursor == truth.index(at: middleX, in: 2), "\(label): down 25 from line 1: \(place(k.app.cursor))")
            k.drag(dx: 0, dy: 20)
            check(k.app.cursor == 131, "\(label): then the short line: \(place(k.app.cursor))")
            k.drag(dx: 0, dy: 20)
            check(k.app.cursor == truth.index(at: middleX, in: 4), "\(label): then line 4, back at its x: \(place(k.app.cursor))")
            k.drag(dx: 0, dy: 300)
            check(k.app.cursor == truth.index(at: middleX, in: 5), "\(label): down past the last line stays on it: \(place(k.app.cursor))")

            // A paragraph of five sentences: the app shows two of them at a time.
            let five = "Dit is de eerste zin van deze ene lange alinea hier. Dit is de tweede zin en die is ook best wel lang. De derde zin volgt meteen daarna in dezelfde alinea. Nummer vier is er ook nog bij om het af te maken. En dan komt de vijfde zin als laatste van allemaal."
            let fiveLines = TextLines(Array(five), field: field, version: 0)
            let last = fiveLines.count - 1, endX = fiveLines.x(of: five.count, in: last)
            k = Keyboard(App(five), field: field, typed: typed)
            k.drag(dx: 0, dy: -12)
            check(k.app.cursor == fiveLines.index(at: endX, in: last - 1), "\(label): five sentences, up 12 from the end: \(k.app.cursor), wanted \(fiveLines.index(at: endX, in: last - 1))")
            k.drag(dx: 0, dy: -40)
            check(k.app.cursor == fiveLines.index(at: endX, in: last - 3), "\(label): five sentences, two more lines up: \(k.app.cursor)")
            k.drag(dx: 0, dy: 60)
            check(k.app.cursor == five.count, "\(label): five sentences, back down to the end: \(k.app.cursor)")

            if typed { check(k.probesSent == 0, "typed text needs no probes") }
        }

        App.ignoresOverrun = true

        // 2. One line (an address field): up and down do nothing, sideways stops at the ends.
        let one = TrackpadCursor.Field(width: nil, fontSize: 17)
        var k = Keyboard(App("yes thats really good"), field: one)
        k.drag(dx: 80, dy: 0)
        check(k.app.cursor == 21, "one line: right past the end stays")
        k.drag(dx: 0, dy: -60)
        check(k.app.cursor == 21, "one line: up does nothing")
        k.drag(dx: -30, dy: -12)
        check(k.app.cursor < 21 && k.app.cursor > 12, "one line: left with a drift up moves left only: \(k.app.cursor)")
        k.drag(dx: -400, dy: 0)
        check(k.app.cursor == 0, "one line: left past the start stays at the start")

        // 3. An unknown width: the cursor still stops at hard line ends, but moves on along a
        // paragraph where it wraps, because the wrap is a guess.
        let guess = TrackpadCursor.Field(width: 398, fontSize: 17)
        k = Keyboard(App(probeText, cursor: 25), field: guess)
        k.drag(dx: 300, dy: 0)
        check(k.app.cursor > 49 && k.app.cursor <= 125, "a guessed width lets sideways travel pass a wrap: \(place(k.app.cursor))")
        k.drag(dx: 4000, dy: 0)
        check(k.app.cursor == 125, "and still stops at the paragraph's end: \(place(k.app.cursor))")

        // 4. Emoji count as one character each.
        k = Keyboard(App("Leuk 😀👍🏽 feest 🇳🇱 hier"), field: one, typed: true)
        k.drag(dx: -4000, dy: 0)
        check(k.app.cursor == 0, "emoji: all the way left is the start: \(k.app.cursor)")

        // 5. The memory: windows fit together, and a window from elsewhere starts it anew.
        var memory = TextMemory()
        memory.observe(before: "", after: "", hasText: false)
        check(memory.startKnown && memory.endKnown, "an empty field is known whole")
        memory.insert("Hallo daar. ")
        memory.insert("Tweede zin.")
        check(String(memory.text) == "Hallo daar. Tweede zin." && memory.cursor == 23 && memory.startKnown, "what is typed is remembered")
        memory.observe(before: "Tweede zin.", after: "", hasText: true)
        check(memory.text.count == 23 && memory.startKnown, "a window of only the last sentence fits and loses nothing")
        memory.deleteBackward()
        memory.observe(before: "Tweede zin", after: "", hasText: true)
        check(String(memory.text) == "Hallo daar. Tweede zin", "a delete is remembered")
        memory.observe(before: "Hallo", after: " daar. ", hasText: true)
        check(memory.cursor == 5 && memory.text.count == 22, "a tap elsewhere is found in what is known: \(memory.cursor)")
        memory.observe(before: "Heel iets anders", after: "", hasText: true)
        check(String(memory.text) == "Heel iets anders" && !memory.startKnown, "another text starts the memory anew")

        // When iOS's cached window around paragraph 2 only reaches back to "\n", a backward probe
        // shifts that narrow window to ("", "\nTweede...") before the app answers; observe must
        // keep waiting rather than clearing the probe.
        var narrow = TextMemory()
        narrow.observe(before: "Eerste ali", after: "nea kort.", hasText: true)
        narrow.move(by: 10)
        check(narrow.observe(before: "\n", after: "Tweede alinea is ook kort.", hasText: true) && narrow.text.count == 46, "forward paragraph probe merges")
        narrow.move(by: -21)
        check(!narrow.observe(before: "", after: "", hasText: false) && narrow.beyond == -1 && narrow.text.count == 46, "transient empty proxy during probe does not wipe memory")
        check(!narrow.observe(before: "", after: "\nTweede alinea is ook kort.", hasText: true) && narrow.beyond == -1, "shifted narrow window waits for the app")
        check(narrow.observe(before: "\n", after: "Tweede alinea is ook kort.", hasText: true) && narrow.startKnown && narrow.text.count == 46, "ignored backward probe marks startKnown without losing paragraph 1")

        print(failures == 0 ? "trackpad: ok" : "trackpad: \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
