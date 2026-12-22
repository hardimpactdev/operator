import CoreText
import SwiftUI
import UIKit

/// Draws emoji so that their memory can be given back.
///
/// iOS keeps the bitmap of every emoji a font has drawn, for as long as the font lives: about
/// 47 KB each at this size, 90 MB for all 1,900 (measured in the simulator, 2026-11-11). Text and
/// labels draw with the system's emoji font, which lives as long as the keyboard, and iOS ends a
/// keyboard near 60 MB. Clearing CoreGraphics' font caches or a memory warning frees nothing.
/// What does: a font of our own, taken out of CoreText's cache (`CTFontRemoveFromCaches`,
/// private) and released. So the emoji view draws with its own font and replaces it after
/// `limit` emoji; the cells keep their pixels, not the font.
@MainActor
enum EmojiInk {
    static let size: CGFloat = 30
    /// Emoji one font draws before it is replaced: at most about 8 MB of bitmaps.
    static let limit = 160
    private static var font: CTFont?
    private static var drawn = 0
    private typealias Remove = @convention(c) (UnsafeRawPointer) -> Void
    private static let remove: Remove? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CTFontRemoveFromCaches")
        .map { unsafeBitCast($0, to: Remove.self) }

    /// `emoji` centred in `rect`, in a UIKit drawing context.
    static func draw(_ emoji: String, in rect: CGRect, context: CGContext) {
        if drawn >= limit { retire() }
        drawn += 1
        autoreleasepool {
            let font = font ?? CTFontCreateWithName("AppleColorEmoji" as CFString, size, nil)
            self.font = font
            let text = NSAttributedString(string: emoji, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            let line = CTLineCreateWithAttributedString(text)
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            context.saveGState()
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            context.textPosition = CGPoint(x: rect.midX - width / 2, y: rect.midY + (ascent - descent) / 2)
            CTLineDraw(line, context)
            context.restoreGState()
        }
    }

    /// Lets go of the font and every bitmap it holds. Also when the emoji view closes.
    static func retire() {
        drawn = 0
        guard let old = font else { return }
        font = nil
        remove?(UnsafeRawPointer(Unmanaged.passUnretained(old).toOpaque()))
    }
}

/// The emoji view's grid: sections side by side that scroll sideways, four rows each, a label
/// above each section. The search results are the same view with one row and no labels.
///
/// UIKit, with its own cell recycling: only the cells on screen exist (about 50 for 1,900 emoji),
/// and they draw through EmojiInk.
struct EmojiGrid: UIViewRepresentable {
    /// A jump the bar asked for. `count` changes with every request, so the same section can be
    /// asked for twice.
    struct Jump: Equatable {
        let id: String
        let count: Int
    }

    var style = EmojiGridView.Style.grid
    let sections: [EmojiGridView.Section]
    let hint: Color
    var jump: Jump?
    let pick: (String) -> Void
    var active: (String) -> Void = { _ in }

    final class Coordinator { var jumps = 0 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> EmojiGridView { EmojiGridView(style: style) }

    func updateUIView(_ view: EmojiGridView, context: Context) {
        view.onPick = pick
        view.onActive = active
        view.hint = UIColor(hint)
        view.set(sections)
        if let jump, jump.count != context.coordinator.jumps {
            context.coordinator.jumps = jump.count
            view.jump(to: jump.id)
        }
    }
}

final class EmojiGridView: UIScrollView, UIScrollViewDelegate {
    struct Section: Equatable {
        let id: String
        let label: String
        let emoji: [String]
    }

    struct Style {
        let cell: CGSize
        let rows: Int
        /// Room for the section's label above its emoji; none without labels.
        let labelHeight: CGFloat
        var height: CGFloat { labelHeight + CGFloat(rows) * cell.height }

        static let grid = Style(cell: CGSize(width: 44, height: 37), rows: 4, labelHeight: 20)
        /// The search results: one row, as tall as the row (44 pt).
        static let results = Style(cell: CGSize(width: 46, height: 44), rows: 1, labelHeight: 0)
    }

    /// Between sections, and from the sides to the first and last column.
    static let gap: CGFloat = 14
    static let side: CGFloat = 9

    let style: Style
    var onPick: ((String) -> Void)?
    /// The section under the left edge changed (the bar marks it).
    var onActive: ((String) -> Void)?
    var hint = UIColor.secondaryLabel {
        didSet { if hint != oldValue { titles.forEach { $0.textColor = hint } } }
    }

    private var sections: [Section] = []
    /// Each section's left edge in the content.
    private var starts: [CGFloat] = []
    private var titles: [UILabel] = []
    /// The cells on screen, by section and place in it.
    private var cells: [Place: EmojiCell] = [:]
    private var spare: [EmojiCell] = []
    private var activeID: String?

    private struct Place: Hashable {
        let section: Int
        let index: Int
    }

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        delegate = self
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = true
        // iOS 26 blurs a scroll view's content along its edges inside the keyboard's glass sheet.
        // Here that cut the section labels and smeared over the search field above (seen on
        // Polar, build 35). The grid has nothing to dissolve into: no edge effects.
        topEdgeEffect.isHidden = true
        bottomEdgeEffect.isHidden = true
        leftEdgeEffect.isHidden = true
        rightEdgeEffect.isHidden = true
        contentInset = UIEdgeInsets(top: 0, left: Self.side, bottom: 0, right: Self.side)
        contentOffset.x = -Self.side
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The view left the screen (ABC, Done, the keyboard hides): its emoji bitmaps can go.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { EmojiInk.retire() }
    }

    private func width(_ section: Section) -> CGFloat {
        CGFloat(max(1, (section.emoji.count + style.rows - 1) / style.rows)) * style.cell.width
    }

    func set(_ new: [Section]) {
        guard new != sections else { return }
        // Frequently Used grows by a column now and then. What is on screen must not move, so the
        // section under the left edge keeps its place.
        let anchor = sections.isEmpty ? nil : leadingSection()
        let within = anchor.map { contentOffset.x - starts[$0] }
        let anchorID = anchor.map { sections[$0].id }
        sections = new
        starts = []
        var x: CGFloat = 0
        for section in new {
            starts.append(x)
            x += width(section) + Self.gap
        }
        contentSize = CGSize(width: max(0, x - Self.gap), height: style.height)
        if let within, let index = new.firstIndex(where: { $0.id == anchorID }) {
            contentOffset.x = starts[index] + within
        }
        for cell in cells.values { recycle(cell) }
        cells = [:]
        titles.forEach { $0.removeFromSuperview() }
        titles = style.labelHeight == 0 ? [] : new.enumerated().map { index, section in
            let title = UILabel()
            title.attributedText = NSAttributedString(string: section.label.uppercased(), attributes: [
                .font: UIFont.systemFont(ofSize: 11, weight: .semibold), .kern: 0.44, .foregroundColor: hint,
            ])
            title.sizeToFit()
            title.frame = CGRect(x: starts[index] + 5, y: 0, width: title.bounds.width, height: style.labelHeight)
            addSubview(title)
            return title
        }
        setNeedsLayout()
    }

    /// The bar's category icon: that section to the left edge.
    func jump(to id: String) {
        guard let index = sections.firstIndex(where: { $0.id == id }) else { return }
        let last = max(-Self.side, contentSize.width - bounds.width + Self.side)
        setContentOffset(CGPoint(x: min(starts[index] - Self.side, last), y: 0), animated: false)
        report(id)
    }

    /// The last section that starts at or before the left edge (40 pt of tolerance, as iOS).
    private func leadingSection() -> Int {
        let edge = contentOffset.x + Self.side + 40
        return max(0, (starts.lastIndex { $0 <= edge }) ?? 0)
    }

    private func report(_ id: String) {
        guard id != activeID else { return }
        activeID = id
        onActive?(id)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !sections.isEmpty else { return }
        report(sections[leadingSection()].id)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if style.labelHeight > 0 {
            let pin = contentOffset.x + Self.side + 5
            for (s, title) in titles.enumerated() where s < sections.count {
                let low = starts[s] + 5
                let high = max(low, starts[s] + width(sections[s]) - title.bounds.width)
                title.frame.origin.x = min(max(pin, low), high)
            }
        }
        let size = style.cell, rows = style.rows
        // One column beyond each edge, so a cell is there before it scrolls in.
        let left = contentOffset.x - size.width, right = contentOffset.x + bounds.width + size.width
        var wanted: Set<Place> = []
        for (s, section) in sections.enumerated() {
            let start = starts[s]
            guard start < right, start + width(section) > left else { continue }
            let columns = (section.emoji.count + rows - 1) / rows
            let first = max(0, Int(((left - start) / size.width).rounded(.down)))
            let last = min(columns - 1, Int(((right - start) / size.width).rounded(.down)))
            guard first <= last else { continue }
            for column in first...last {
                for row in 0..<rows where column * rows + row < section.emoji.count {
                    wanted.insert(Place(section: s, index: column * rows + row))
                }
            }
        }
        for (place, cell) in cells where !wanted.contains(place) {
            recycle(cell)
            cells[place] = nil
        }
        for place in wanted where cells[place] == nil {
            let cell = spare.popLast() ?? EmojiCell()
            let section = sections[place.section]
            cell.emoji = section.emoji[place.index]
            cell.accessibilityIdentifier = style.labelHeight == 0 ? "emoji-result-\(place.index)"
                : section.id == "recent" && place.index == 0 ? "emoji-cell-0" : "emoji-cell"
            cell.frame = CGRect(x: starts[place.section] + CGFloat(place.index / rows) * size.width,
                                y: style.labelHeight + CGFloat(place.index % rows) * size.height,
                                width: size.width, height: size.height)
            cell.isHidden = false
            if cell.superview == nil { addSubview(cell) }
            cells[place] = cell
        }
    }

    private func recycle(_ cell: EmojiCell) {
        cell.isHidden = true
        cell.emoji = nil
        spare.append(cell)
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: self)
        guard point.y >= style.labelHeight, point.y < style.height else { return }
        let row = Int((point.y - style.labelHeight) / style.cell.height)
        for (s, section) in sections.enumerated() {
            let x = point.x - starts[s]
            guard x >= 0, x < width(section) else { continue }
            let index = Int(x / style.cell.width) * style.rows + row
            if index < section.emoji.count { onPick?(section.emoji[index]) }
            return
        }
    }
}

/// One emoji, drawn once into the cell's own pixels.
private final class EmojiCell: UIView {
    var emoji: String? {
        didSet {
            guard emoji != oldValue else { return }
            accessibilityLabel = emoji
            setNeedsDisplay()
        }
    }

    init() {
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let emoji, let context = UIGraphicsGetCurrentContext() else { return }
        EmojiInk.draw(emoji, in: bounds, context: context)
    }
}
