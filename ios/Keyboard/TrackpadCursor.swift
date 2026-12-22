import CoreGraphics
import CoreText
import Foundation

/// Where the space bar trackpad puts the cursor, after Apple's keyboard.
///
/// Apple (measured in the simulator and read from UIKitCore, 2026-11-11): the held space bar moves
/// a point over the laid-out text, and the cursor takes the position closest to that point. So:
/// - sideways the cursor moves by the real width of the letters, and stops at the end and at the
///   start of its line; it never crosses to another line;
/// - half a line height of vertical travel changes the line, each line height after that the
///   next, and nothing happens beyond the first and the last line;
/// - the point keeps its x through a line change: up over a short line and on to a long one, the
///   cursor is back where it was sideways.
///
/// A keyboard extension gets no layout from the app, and only one call, which moves the cursor by
/// characters. So the lines are worked out here, with CoreText, from the text the keyboard
/// remembers (TextMemory), in the system font at the size and width the field most likely has.
/// Hard line breaks are certain; where a paragraph wraps is exact only when the width is.
///
/// Where the travel leads out of the remembered text, the cursor is sent one character beyond it
/// (`probe`), and the app's answer shows what is there: more text, a line break, or nothing.
struct TrackpadCursor {
    /// How the field most likely lays out its text.
    struct Field: Equatable {
        /// The width its text wraps at; nil for a field of one line.
        var width: CGFloat?
        var fontSize: CGFloat = 17
        /// The width is known to be exact, so the cursor also stops at the end of a wrapped line,
        /// as Apple's does. Otherwise it stops only at hard line ends and moves on along the
        /// paragraph: a wrong guess must never hold it in the middle of a line.
        var exact = false
    }

    let field: Field
    private var layout: TextLines?
    /// The cursor's settled place in the memory (as `index - memory.shift`, so it survives text
    /// found before it), the finger's travel beyond that place's own x, and the point's distance
    /// from the middle of its line.
    private var anchor: Int?
    private var anchorEpoch = -1
    private var residue: CGFloat = 0
    private var y: CGFloat = 0
    /// The x the finger chose; a short line on the way does not change it.
    private var stickyX: CGFloat?
    /// Travel not yet turned into a move: the app's answer to a probe is awaited.
    private var owed = CGVector.zero
    private var probes = 0
    /// Probes one piece of travel may send before it settles for what is known.
    private static let probeLimit = 6

    init(field: Field) {
        self.field = field
    }

    /// All travel has been turned into moves, and no answer from the app is awaited.
    var isSettled: Bool { owed == .zero && probes == 0 }

    /// The finger moved by `dx`, `dy` points (already accelerated); with no travel, the app may
    /// have answered. Returns how many characters to move the cursor (right is positive), for
    /// `adjustTextPosition(byCharacterOffset:)`; the memory is told the same.
    mutating func move(dx: CGFloat, dy: CGFloat, in memory: inout TextMemory) -> Int {
        owed.dx += dx
        owed.dy += dy
        // A probe is out: its answer decides everything else.
        guard memory.beyond == 0 else { return 0 }
        if layout?.version != memory.version || layout == nil {
            layout = TextLines(memory.text, field: field, version: memory.version)
        }
        guard let lines = layout, !lines.isEmpty else { return 0 }
        // Where the travel starts from: the cursor, before any probe moves it.
        if anchor == nil || anchorEpoch != memory.epoch {
            anchor = memory.cursor - memory.shift
            anchorEpoch = memory.epoch
        }
        let from = min(max((anchor ?? 0) + memory.shift, 0), memory.text.count)
        var line = lines.line(of: from)
        let fromX = lines.x(of: from, in: line)
        var sticky = stickyX ?? fromX

        // Up and down: the line whose band the point is in.
        var newY = y + owed.dy
        var steps = 0
        while newY > lines.lineHeight / 2 { steps += 1; newY -= lines.lineHeight }
        while newY < -lines.lineHeight / 2 { steps -= 1; newY += lines.lineHeight }
        var target = line + steps
        var need = 0  // -1: text before the memory is needed, 1: text after it
        if target < 0 {
            if memory.startKnown { target = 0; newY = -lines.lineHeight / 2 } else { need = -1 }
        } else if target >= lines.count {
            if memory.endKnown { target = lines.count - 1; newY = lines.lineHeight / 2 } else { need = 1 }
        } else if steps != 0, target == lines.count - 1, !memory.endKnown, !lines.endsAtBreak(target), lines.width(target) < sticky {
            // The last remembered line may run on past what is remembered.
            need = 1
        }
        // Where a paragraph wraps depends on all of it from its start. A line change inside or
        // into a paragraph whose start is not remembered needs that start first.
        if need == 0, steps != 0, !memory.startKnown,
           lines.firstLine(ofParagraphAt: line) == 0 || lines.firstLine(ofParagraphAt: target) == 0 {
            need = -1
        }

        var index = from
        var x = fromX + residue
        if need == 0 {
            if steps != 0 {
                // The point moves freely with a line change, as Apple's: sideways travel in the
                // same move shifts the point, and the cursor takes the line's closest place.
                line = target
                sticky = min(max(sticky + owed.dx, 0), max(sticky, field.width ?? lines.width(line)))
                index = lines.index(at: sticky, in: line)
                x = min(sticky, lines.width(line))
            } else if owed.dx != 0 {
                // Over a short line, the point may still sit to the right of its end (from a wider
                // line above or below); sideways travel moves that point first.
                let overShortLine = sticky > lines.width(line)
                let limit = max(sticky, field.width ?? lines.width(line))
                x = (overShortLine ? sticky : x) + owed.dx
                if !field.exact, !overShortLine {
                    // Along the paragraph: past a wrapped line's end the travel goes on along the next.
                    while x > lines.width(line), !lines.endsParagraph(line) { x -= lines.width(line); line += 1 }
                    while x < 0, !lines.startsParagraph(line) { line -= 1; x += lines.width(line) }
                }
                // No further than the line's ends (or the point's place beyond a short line).
                // At the edge of the memory there may be more.
                if x > lines.width(line) {
                    if line == lines.count - 1, !memory.endKnown, !lines.endsAtBreak(line) { need = 1 }
                    x = min(x, overShortLine ? limit : lines.width(line))
                } else if x < 0 {
                    if line == 0, !memory.startKnown { need = -1 }
                    x = 0
                }
                index = lines.index(at: x, in: line)
                sticky = x
                x = min(x, lines.width(line))
            }
        }

        if need != 0, probes < Self.probeLimit {
            // To the edge of the memory and one character beyond. The travel stays owed.
            probes += 1
            let offset = need > 0 ? memory.text.count - memory.cursor + 1 : -memory.cursor - 1
            memory.move(by: offset)
            return offset
        }
        if need != 0, steps != 0 {
            // The app did not show enough: stay on the line, as at the text's edge.
            line = lines.line(of: from)
            index = from
            x = fromX + residue
            steps = 0
            newY = min(max(y + owed.dy, -lines.lineHeight / 2), lines.lineHeight / 2)
        }

        let offset = index - memory.cursor
        memory.move(by: offset)
        anchor = index - memory.shift
        if steps != 0 || owed.dx != 0 {
            residue = x - lines.x(of: index, in: line)
            stickyX = sticky
        } else if stickyX == nil {
            stickyX = sticky
        }
        y = newY
        owed = .zero
        probes = 0
        return offset
    }
}

/// The lines of a text as a field of a given width would show them (CoreText's line breaking,
/// which is the text view's for plain text in one font).
struct TextLines {
    private struct Line {
        /// Places in the text, in characters; `end` excludes the line break.
        let start: Int
        let end: Int
        let line: CTLine
        let width: CGFloat
        /// A hard line break follows (in the text), or precedes.
        let breakAfter: Bool
        let breakBefore: Bool
        /// The line is its paragraph's last, or first, as far as the text goes.
        let endsParagraph: Bool
        let startsParagraph: Bool
        /// The cursor's last place on this line. A wrapped line owns the space it wraps at; the
        /// place after that space is the next line's first.
        let lastCaret: Int
        /// The paragraph's start in UTF-16, which CoreText counts the line's offsets from.
        let paragraph: Int
    }

    let version: Int
    let lineHeight: CGFloat
    private var lines: [Line] = []
    /// The UTF-16 offset of every character, and of the text's end.
    private var offsets: [Int] = [0]

    var count: Int { lines.count }
    var isEmpty: Bool { lines.isEmpty }

    init(_ text: [Character], field: TrackpadCursor.Field, version: Int) {
        self.version = version
        let font = CTFontCreateUIFontForLanguage(.system, field.fontSize, nil) ?? CTFontCreateWithName("Helvetica" as CFString, field.fontSize, nil)
        lineHeight = CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)
        offsets.reserveCapacity(text.count + 1)
        for character in text { offsets.append(offsets[offsets.count - 1] + character.utf16.count) }
        let attributes = [kCTFontAttributeName: font] as CFDictionary
        var start = 0
        // Every paragraph, the empty ones too: an empty line is a place for the cursor.
        while start <= text.count {
            var end = start
            while end < text.count, text[end] != "\n" { end += 1 }
            let string = CFAttributedStringCreate(nil, String(text[start..<end]) as CFString, attributes)!
            let typesetter = CTTypesetterCreateWithAttributedString(string)
            let length = offsets[end] - offsets[start]
            var at = 0
            repeat {
                let suggested = field.width.map { CTTypesetterSuggestLineBreak(typesetter, at, Double($0)) } ?? (length - at)
                let taken = max(suggested, min(1, length - at))
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: at, length: taken))
                let first = character(atUTF16: offsets[start] + at), last = character(atUTF16: offsets[start] + at + taken)
                let endsParagraph = at + taken >= length
                let wrapsAtSpace = !endsParagraph && last > first && (text[last - 1] == " " || text[last - 1] == "\t")
                lines.append(Line(start: first, end: last, line: line,
                                  width: CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil) - (endsParagraph ? 0 : CTLineGetTrailingWhitespaceWidth(line))),
                                  breakAfter: endsParagraph && end < text.count, breakBefore: at == 0 && start > 0,
                                  endsParagraph: endsParagraph, startsParagraph: at == 0,
                                  lastCaret: wrapsAtSpace ? last - 1 : last, paragraph: offsets[start]))
                at += taken
            } while at < length
            start = end + 1
        }
    }

    private func character(atUTF16 offset: Int) -> Int {
        // The last character that starts at or before the offset (CoreText keeps to characters).
        var low = 0, high = offsets.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if offsets[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// The first line of the paragraph that `line` belongs to, as far as the text goes.
    func firstLine(ofParagraphAt line: Int) -> Int {
        var first = min(max(line, 0), lines.count - 1)
        while first > 0, !lines[first].startsParagraph { first -= 1 }
        return first
    }

    func width(_ line: Int) -> CGFloat { lines[line].width }
    func endsParagraph(_ line: Int) -> Bool { lines[line].endsParagraph }
    func startsParagraph(_ line: Int) -> Bool { lines[line].startsParagraph }
    /// The line ends, or starts, at a hard line break that is in the text.
    func endsAtBreak(_ line: Int) -> Bool { lines[line].breakAfter }
    func startsAtBreak(_ line: Int) -> Bool { lines[line].breakBefore }

    /// The line the cursor at `index` shows on.
    func line(of index: Int) -> Int {
        lines.firstIndex { index >= $0.start && index <= $0.lastCaret } ?? max(0, lines.count - 1)
    }

    func x(of index: Int, in line: Int) -> CGFloat {
        let item = lines[line]
        let place = offsets[min(max(index, item.start), item.end)] - item.paragraph
        return CGFloat(CTLineGetOffsetForStringIndex(item.line, place, nil))
    }

    /// The cursor's place on `line` closest to `x`.
    func index(at x: CGFloat, in line: Int) -> Int {
        let item = lines[line]
        let found = CTLineGetStringIndexForPosition(item.line, CGPoint(x: x, y: 0))
        guard found != kCFNotFound else { return item.start }
        return min(max(character(atUTF16: found + item.paragraph), item.start), item.lastCaret)
    }
}
