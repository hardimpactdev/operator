// Checks operator-native's paste check (native/Sources/OperatorNative/PasteCheck.swift) without
// Accessibility: the snapshot comparison and the watch loop over a scripted sequence of reads.
//   swiftc native/Sources/OperatorNative/PasteCheck.swift scripts/test-paste-check.swift -o /tmp/t && /tmp/t
import Foundation

@main
struct PasteCheckTests {
    static func snapshot(_ length: Int?, _ selection: (Int, Int)?, fromValue: Bool = false) -> PasteSnapshot {
        PasteSnapshot(length: length, selection: selection.map { CFRange(location: $0.0, length: $0.1) }, fromValue: fromValue)
    }

    /// Runs the watch over `reads` (the last one repeats) and returns its answer and how many reads it took.
    static func watch(before: PasteSnapshot, _ reads: [PasteSnapshot]) -> (Bool?, Int) {
        var index = 0
        var answer: Bool??
        PasteCheck.watch(read: {
            defer { index += 1 }
            return reads[min(index, reads.count - 1)]
        }, before: before) { answer = $0 }
        // Keep an input source on RunLoop.main so run(until:) services DispatchQueue.main in a CLI tool.
        let keepAlive = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in }
        defer { keepAlive.invalidate() }
        let deadline = Date().addingTimeInterval(10)
        while answer == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard let answer else { fatalError("the watch never answered") }
        return (answer, index)
    }

    static func main() {
        // Typed into an empty field: the length grows.
        precondition(snapshot(0, (0, 0)).landed(now: snapshot(5, (5, 0))) == true)
        // A selection replaced by text of the same length: the length stays, the caret moves.
        let selected = snapshot(20, (4, 6))
        precondition(selected.landed(now: snapshot(20, (10, 0))) == true, "same-length replacement counts as landed")
        // Nothing changed: not landed.
        precondition(selected.landed(now: selected) == false)
        // Only the selection can be read (no AXNumberOfCharacters): the caret still tells.
        precondition(snapshot(nil, (3, 0)).landed(now: snapshot(nil, (8, 0))) == true)
        precondition(snapshot(nil, (3, 0)).landed(now: snapshot(nil, (3, 0))) == false)
        // Only the length (an element without a selection range).
        precondition(snapshot(7, nil).landed(now: snapshot(9, nil)) == true)
        precondition(snapshot(7, nil).landed(now: snapshot(7, nil)) == false)
        // Unreadable after the paste: fail open (nil), never "did not land".
        precondition(selected.landed(now: snapshot(nil, nil)) == nil)
        precondition(snapshot(7, nil).landed(now: snapshot(nil, (1, 0))) == nil)
        precondition(snapshot(nil, nil).isEmpty && !snapshot(0, nil).isEmpty)

        // The watch stops at the first change.
        var (answer, reads) = watch(before: selected, [selected, selected, snapshot(20, (10, 0))])
        precondition(answer == true && reads == 3, "landed on the third read, got \(String(describing: answer)) after \(reads)")
        // Unchanged for the whole window: not landed (about 1 s of 25 ms reads).
        (answer, reads) = watch(before: selected, [selected])
        precondition(answer == false && reads >= 40, "not landed after the window, got \(String(describing: answer)) after \(reads)")
        // Unreadable during the watch: trusted.
        (answer, _) = watch(before: selected, [selected, snapshot(nil, nil)])
        precondition(answer == nil)
        print("Paste check: length, selection, same-length replacement and fail-open checks passed.")
    }
}
