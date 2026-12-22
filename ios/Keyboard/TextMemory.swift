import Foundation

/// What the keyboard knows of the text in the app's field.
///
/// iOS shows a keyboard only a window of the text: about two sentences before the cursor and the
/// rest of the current sentence after it, at most 300 characters each way, and nothing beyond the
/// next line break (measured in the simulator, 2026-11-11). The window follows the cursor.
/// That is too little to know where the lines of a paragraph wrap, which the space bar trackpad
/// needs to move the cursor up and down as Apple's keyboard does.
///
/// So the keyboard remembers. Everything it types, deletes and moves goes through here, and every
/// window it is shown is fitted onto what it has. A field that started empty is known whole.
/// A window that does not fit (another field, or the app changed the text) starts the memory anew.
struct TextMemory {
    /// The known stretch of the text, and the cursor in it.
    private(set) var text: [Character] = []
    private(set) var cursor = 0
    /// `text` starts where the field's text starts, and ends where it ends.
    private(set) var startKnown = false
    private(set) var endKnown = false
    /// The cursor was sent this many characters past the known stretch (right is positive). The
    /// app's next window shows whether there was text to move into.
    private(set) var beyond = 0
    /// Where the cursor was before that move.
    private var beyondFrom = 0
    /// Counts every change of `text`, so a layout of it can be kept until the next one.
    private(set) var version = 0
    /// Counts every fresh start of `text`, so a saved place in it knows when the stretch was replaced.
    private(set) var epoch = 0
    /// How far the known stretch has grown at its front (less what was dropped there): a place in
    /// it noted earlier is now that much further on.
    private(set) var shift = 0

    private static let limit = 6000

    init() {}

    /// A text that is known whole (the keyboard's own search field).
    init(whole: String, cursor: Int) {
        text = Array(whole)
        self.cursor = min(max(cursor, 0), text.count)
        startKnown = true
        endKnown = true
    }

    mutating func reset() {
        let nextEpoch = epoch + 1
        self = TextMemory()
        epoch = nextEpoch
    }

    // MARK: What the keyboard does

    mutating func insert(_ inserted: String) {
        settle()
        let characters = Array(inserted)
        text.insert(contentsOf: characters, at: cursor)
        cursor += characters.count
        version += 1
    }

    mutating func deleteBackward() {
        settle()
        guard cursor > 0 else { return }
        text.remove(at: cursor - 1)
        cursor -= 1
        version += 1
    }

    /// The cursor is asked to move. Past the known stretch the app may or may not follow.
    mutating func move(by offset: Int) {
        let wanted = cursor + beyond + offset
        if beyond == 0 { beyondFrom = cursor }
        cursor = min(max(wanted, 0), text.count)
        beyond = wanted - cursor
        if (beyond < 0 && startKnown) || (beyond > 0 && endKnown) { beyond = 0 }
    }

    /// The app did not answer a move past the known stretch: there is no text there.
    mutating func settle() {
        guard beyond != 0 else { return }
        if beyond > 0, cursor == text.count { endKnown = true }
        if beyond < 0, cursor == 0 { startKnown = true }
        beyond = 0
    }

    // MARK: What the app shows

    /// Fits the app's window onto the memory. Returns false while the app has not yet answered a
    /// move past the known stretch (the window is still the old one).
    @discardableResult
    mutating func observe(before: String, after: String, hasText: Bool) -> Bool {
        let b = Array(before), a = Array(after), window = b + a
        // While a move past the memory is in flight, UIKit's proxy can briefly report no text
        // (hasText == false, before/after empty) before the app's window arrives; moving the
        // cursor never empties a field.
        if window.isEmpty {
            guard beyond == 0, !hasText else { return beyond == 0 }
            if !text.isEmpty { version += 1; epoch += 1 }
            text = []
            cursor = 0
            beyond = 0
            shift = 0
            startKnown = true
            endKnown = true
            return true
        }
        if beyond != 0 {
            // Where the cursor is if the app followed, shown by text the memory already has.
            let followed = cursor + beyond - b.count
            if fits(window, at: followed, touching: false) {
                merge(window, at: followed, cursorIn: b.count)
                return true
            }
            // The cursor is still where it was before the move: the app ignores a move that leads
            // out of its text. So there is no text beyond the memory's edge. (A move from the
            // edge itself cannot be told from no answer yet; that one waits for `settle`.)
            if beyondFrom != cursor, fits(window, at: beyondFrom - b.count, touching: false) {
                if beyond > 0 { endKnown = true } else { startKnown = true }
                beyond = 0
                merge(window, at: beyondFrom - b.count, cursorIn: b.count)
                return true
            }
            // One step back over a line break: the cursor now ends the paragraph above, and the
            // app shows no break after it. The step itself says the break is there.
            if beyond == -1, a.isEmpty, cursor == 0, fits(window + ["\n"], at: -1 - window.count, touching: true) {
                merge(window + ["\n"], at: -1 - window.count, cursorIn: b.count)
                return true
            }
            // The app has not answered yet: iOS only shifted the window it had (to that window's
            // own edge when it was narrower than the memory).
            if fits(window, at: cursor - b.count, touching: false) { return false }
            if beyond < 0, b.isEmpty, beyondFrom > 0, (0..<beyondFrom).contains(where: { fits(window, at: $0, touching: false) }) { return false }
            if beyond > 0, a.isEmpty, beyondFrom < text.count, ((beyondFrom + 1)...text.count).contains(where: { fits(window, at: $0 - window.count, touching: false) }) { return false }
            // The app followed into text that only touches the memory (a line break and what
            // comes after it). The move itself says they touch.
            if fits(window, at: followed, touching: true) {
                merge(window, at: followed, cursorIn: b.count)
                return true
            }
        } else if fits(window, at: cursor - b.count, touching: text.isEmpty) {
            merge(window, at: cursor - b.count, cursorIn: b.count)
            return true
        }
        // The cursor is somewhere else in what is known (a tap in the text).
        if let place = find(window, near: cursor - b.count) {
            merge(window, at: place, cursorIn: b.count)
            return true
        }
        text = window
        cursor = b.count
        beyond = 0
        shift = 0
        startKnown = false
        endKnown = false
        version += 1
        epoch += 1
        return true
    }

    /// `window`, laid over the memory from `place` (which may be before its start), agrees with it
    /// wherever they overlap. Without overlap they must touch, and only when `touching` allows it.
    private func fits(_ window: [Character], at place: Int, touching: Bool) -> Bool {
        let low = max(place, 0), high = min(place + window.count, text.count)
        guard low < high else { return touching && place <= text.count && place + window.count >= 0 }
        for index in low..<high where text[index] != window[index - place] { return false }
        return true
    }

    /// Another place where the window fits, with enough overlap to be sure; the closest to `near`.
    private func find(_ window: [Character], near: Int) -> Int? {
        let need = min(16, window.count, text.count)
        guard need >= 6 else { return nil }
        var best: Int?
        for place in (need - window.count)...(text.count - need) {
            let low = max(place, 0), high = min(place + window.count, text.count)
            guard high - low >= need, fits(window, at: place, touching: false) else { continue }
            if best == nil || abs(place - near) < abs(best! - near) { best = place }
        }
        return best
    }

    private mutating func merge(_ window: [Character], at place: Int, cursorIn: Int) {
        var place = place
        if place < 0 {
            text.insert(contentsOf: window[0..<(-place)], at: 0)
            shift -= place
            // The app showed text before what was thought to be the start.
            startKnown = false
            place = 0
            version += 1
        }
        if place + window.count > text.count {
            text.append(contentsOf: window[(text.count - place)...])
            endKnown = false
            version += 1
        }
        cursor = place + cursorIn
        beyond = 0
        trim()
    }

    /// Keeps the memory small: the far end goes first.
    private mutating func trim() {
        guard text.count > Self.limit else { return }
        let extra = text.count - Self.limit
        if cursor > text.count / 2 {
            text.removeFirst(extra)
            cursor -= extra
            shift -= extra
            startKnown = false
        } else {
            text.removeLast(extra)
            endKnown = false
        }
        version += 1
    }
}
