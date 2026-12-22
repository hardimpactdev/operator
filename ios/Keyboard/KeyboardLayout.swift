import CoreGraphics

enum KeyboardMetrics {
    static let keyHeight: CGFloat = 48
    static let keyRadius: CGFloat = 7  // Slightly less round than 9
    /// The top row's numbers in the key's top right corner, and the return key's server dot
    /// centred on the same spot.
    static let cornerMarkTop: CGFloat = 2.5
    static let cornerMarkTrailing: CGFloat = 4.5
    static let dotTop: CGFloat = 5.9  // measured: the dot's centre on the digits' centre (8.0, 8.4 from the corner)
    static let dotTrailing: CGFloat = 5.5
    static let gap: CGFloat = 6
    static let side: CGFloat = 5
    static let bottom: CGFloat = 8
    static let strip: CGFloat = 22
    /// Apple's keyboard on the maintainer's phone (measured on screenshots): 50.5 pt from the
    /// sheet's top edge to the first key row with the suggestion bar, the words centred at 47% of
    /// that; 25.5 pt without the bar.
    static let sheetToKeys: CGFloat = 50.5
    static let wordsAt: CGFloat = 0.47
    /// iOS's sheet starts at our view's top edge when a field is tapped (measured on the maintainer's phone,
    /// 2026-10-03: 0 pt); only right after switching from Apple's taller keyboard does the sheet
    /// reach about 16 pt higher, until the keyboard is shown again. So the keyboard provides all of
    /// the top room itself.
    static let defaultSheetMargin: CGFloat = 0
    /// The handle band at the top: a grabber that switches between the full and
    /// the minimal keyboard. After a globe switch iOS still adds about 17 pt above the keyboard,
    /// whatever its height (measured on the phone with and without this band); the handle makes
    /// that room read as part of the top bar.
    static let handleBand: CGFloat = 17
    /// The handle's top, from the sheet edge: as far as iOS's band reaches, so the keyboard looks the
    /// same with and without it.
    static let handleTop: CGFloat = 17
    /// Below the band: the handle (5) and 17 pt under it (the band's 17 pt matched
    /// below the handle). Content (words, keys) starts this far below the band.
    static let handleClear: CGFloat = 5 + 17
    /// The suggestion words' letters start this far below their row's top (17 pt text in the 22 pt
    /// row, measured on the phone): the row moves up by it, so the letters are 17 pt below the handle.
    static let wordsInk: CGFloat = 4.6
    static let height: CGFloat = handleBand + (sheetToKeys - defaultSheetMargin) + 4 * keyHeight + 3 * gap + bottom
    /// Fields without suggestions (autocorrection off, as many search and URL fields): no bar, and
    /// the keyboard as short as Apple's then.
    static let compactSheetToKeys: CGFloat = handleClear
    static let compactHeight: CGFloat = handleBand + (compactSheetToKeys - defaultSheetMargin) + 4 * keyHeight + 3 * gap + bottom
    /// Minimal mode: the handle and the full keyboard's bottom row. The keys sit
    /// 17 pt below the handle, and 8 pt remain under them, as on the full keyboard.
    static let minimalHeight: CGFloat = handleBand + handleClear + keyHeight + bottom
    /// The emoji view's search field sits where the suggestions do: 34 pt tall, 10 pt from the sides.
    static let searchFieldHeight: CGFloat = 34
    static let searchFieldSide: CGFloat = 10
    /// While searching emoji the keyboard grows by a row of results (44 pt) and its gap to the keys.
    static let searchResults: CGFloat = 44
    static let searchRoom: CGFloat = searchResults + gap

    /// Minimal mode always stays one row tall. The emoji view always has the strip's room, for its
    /// search field; the grid takes the four key rows' place.
    static func totalHeight(minimal: Bool, suggestions: Bool, emoji: Bool, search: Bool = false) -> CGFloat {
        if minimal { return minimalHeight }
        if emoji { return height + (search ? searchRoom : 0) }
        return suggestions ? height : compactHeight
    }

    /// How far a finger travels down return for the full recording preview, and the fraction of
    /// that travel still held on release before dictation starts. Sliding back below it cancels.
    static let dictateTravel: CGFloat = 48
    static let dictateCommit: CGFloat = 0.7
}

/// Every key's place, computed once per width, for both drawing and touch handling (so they always
/// agree). The grid follows the design (../design/DESIGN.md): 48 pt keys, 6 pt apart both ways; row
/// 3's units (9.9 over 8 gaps) also place the bottom row.
enum KeyKind: Equatable {
    case character(String, number: String?)
    case shift, delete, numbers, space, returnKey, emoji
    /// Return's place while searching emoji: back to the letters.
    case done
    /// The bottom row while recording. Cancel replaces 123, the duration key (tap to pause)
    /// replaces emoji, and Stop replaces return. Space stays space (it draws the waveform) and
    /// period stays period, so text can be corrected without stopping.
    case barCancel, barPause, barStop
}

struct KeySpec: Identifiable, Equatable {
    let id: String
    let kind: KeyKind
    let frame: CGRect
    let row: Int
}

enum KeyboardLayout {
    static let letterRows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"].map { $0.map(String.init) }
    static let numberRows = ["1234567890", "-/:;()€&@\"", ".,?!'"].map { $0.map(String.init) }
    /// The second number page (iOS's #+= page, with € first for Dutch).
    static let symbolRows = ["[]{}#%^*+=", "_\\|~<>€£¥•", ".,?!'"].map { $0.map(String.init) }

    /// Height of the four rows.
    static var height: CGFloat { 4 * KeyboardMetrics.keyHeight + 3 * KeyboardMetrics.gap }

    /// Height of the minimal layout's keys area: one row.
    static var minimalHeight: CGFloat { KeyboardMetrics.keyHeight }

    static func keys(width: CGFloat, numbers: Bool, symbols: Bool = false, recording: Bool = false, search: Bool = false) -> [KeySpec] {
        let side = KeyboardMetrics.side, gap = KeyboardMetrics.gap, h = KeyboardMetrics.keyHeight
        let rows = numbers ? (symbols ? symbolRows : numberRows) : letterRows
        var keys: [KeySpec] = []
        func y(_ row: Int) -> CGFloat { CGFloat(row) * (h + gap) }

        /// Equal keys from `x0` to `x1`.
        func run(_ labels: [String], row: Int, from x0: CGFloat, to x1: CGFloat, numbers hints: Bool = false) {
            let w = (x1 - x0 - CGFloat(labels.count - 1) * gap) / CGFloat(labels.count)
            for (i, label) in labels.enumerated() {
                let number = hints ? String((i + 1) % 10) : nil
                keys.append(KeySpec(id: "r\(row)-\(label)", kind: .character(label, number: number),
                                    frame: CGRect(x: x0 + CGFloat(i) * (w + gap), y: y(row), width: w, height: h), row: row))
            }
        }

        run(rows[0], row: 0, from: side, to: width - side, numbers: !numbers)
        let inset: CGFloat = numbers ? 0 : 20
        run(rows[1], row: 1, from: side + inset, to: width - side - inset)

        let wide = wideKey(width: width)
        keys.append(KeySpec(id: "shift", kind: .shift, frame: CGRect(x: side, y: y(2), width: wide, height: h), row: 2))
        run(rows[2], row: 2, from: side + wide + gap, to: width - side - wide - gap)
        keys.append(KeySpec(id: "delete", kind: .delete, frame: CGRect(x: width - side - wide, y: y(2), width: wide, height: h), row: 2))

        keys.append(contentsOf: bottomRow(width: width, y: y(3), row: 3, recording: recording, search: search))
        return keys
    }

    /// Keep space, period and return in place; one wide delete replaces 123 and emoji.
    static func minimalKeys(width: CGFloat, recording: Bool = false) -> [KeySpec] {
        let keys = bottomRow(width: width, y: 0, row: 0, recording: recording)
        if recording { return keys }
        let delete = KeySpec(id: "delete", kind: .delete,
                             frame: keys[0].frame.union(keys[1].frame), row: 0)
        return [delete] + Array(keys.dropFirst(2))
    }

    /// 123, emoji, space, period, return. The duration key stays one unit wide, so Cancel stays
    /// as wide as Shift and Stop stays where return was. `recording` switches the hit targets:
    /// Cancel, pause (the duration key) and Stop. Space and period keep typing. `search` (the
    /// emoji search): Done replaces return.
    static func bottomRow(width: CGFloat, y: CGFloat, row: Int, recording: Bool = false, search: Bool = false) -> [KeySpec] {
        let side = KeyboardMetrics.side, gap = KeyboardMetrics.gap, h = KeyboardMetrics.keyHeight
        let unit = rowUnit(width: width)
        let wide = unit * 1.45
        let inner = width - 2 * side
        let waveW = inner - 2 * wide - 2 * unit - 4 * gap
        var x = side
        func place(_ id: String, _ kind: KeyKind, _ w: CGFloat) -> KeySpec {
            let spec = KeySpec(id: id, kind: kind, frame: CGRect(x: x, y: y, width: w, height: h), row: row)
            x += w + gap
            return spec
        }
        return [
            place(recording ? "bar-cancel" : "numbers", recording ? .barCancel : .numbers, wide),
            place(recording ? "bar-pause" : "emoji", recording ? .barPause : .emoji, unit),
            place("space", .space, waveW),
            place("period", .character(".", number: nil), unit),
            search ? place("done", .done, wide) : place(recording ? "bar-stop" : "return", recording ? .barStop : .returnKey, wide),
        ]
    }

    /// One letter's width on the bottom row: (row width − 8 gaps) / 9.9.
    static func rowUnit(width: CGFloat) -> CGFloat {
        let inner = width - 2 * KeyboardMetrics.side
        return (inner - 8 * KeyboardMetrics.gap) / 9.9
    }

    static func wideKey(width: CGFloat) -> CGFloat { rowUnit(width: width) * 1.45 }

    /// The key a touch belongs to: its row by height (the gaps split between rows, and touches above
    /// or below the rows count for the first or last row), then the horizontally nearest key in that
    /// row, so taps in the gaps and at the edges still land, as on Apple's keyboard.
    static func key(at point: CGPoint, in keys: [KeySpec]) -> KeySpec? {
        let rows = Dictionary(grouping: keys, by: \.row).map { row, specs in
            (row: row, top: specs.map(\.frame.minY).min()!, bottom: specs.map(\.frame.maxY).max()!)
        }.sorted { $0.top < $1.top }
        guard !rows.isEmpty else { return nil }
        // The row whose band (halfway into the gaps on both sides) holds the point; the first or
        // last row beyond them.
        var chosen = rows[rows.count - 1].row
        for (i, r) in rows.enumerated() {
            let limit = i + 1 < rows.count ? (r.bottom + rows[i + 1].top) / 2 : .infinity
            if point.y < limit { chosen = r.row; break }
        }
        return keys.filter { $0.row == chosen }.min { distance(point.x, $0.frame) < distance(point.x, $1.frame) }
    }

    private static func distance(_ x: CGFloat, _ frame: CGRect) -> CGFloat {
        x < frame.minX ? frame.minX - x : x > frame.maxX ? x - frame.maxX : 0
    }
}
