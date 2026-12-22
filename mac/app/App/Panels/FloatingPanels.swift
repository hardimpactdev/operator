import AppKit

// AppKit only, so scripts can compile this file alone (the full-screen Spaces check).

/// The floating windows' history level and the Spaces they join.
enum FloatingPanel {
    /// The status-bar level (kCGStatusWindowLevel), as overlay.rs and history.rs set it.
    static let level = NSWindow.Level(rawValue: 25)

    /// overlay.rs `OVERLAY_COLLECTION_BEHAVIOR`: all Spaces (1 << 0), stationary (1 << 4),
    /// ignoresCycle (1 << 6), fullScreenAuxiliary (1 << 8) and canJoinAllApplications (1 << 18).
    /// The last flag lets the window join another app's full-screen Space and Stage Manager set.
    /// An ordinary NSWindow joins neither: both windows must be NSPanels.
    static let collectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary, .canJoinAllApplications,
    ]

    /// The screen under the pointer, in AppKit's logical, bottom-left coordinates. Never mix in
    /// CoreGraphics display bounds: they are unscaled and miss Retina screens.
    static func screenUnderPointer() -> NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
    }
}

/// The recording overlay's window: borderless, non-activating, click-through. It never becomes
/// key or main, so the app the dictation pastes into keeps its focus. Show it with
/// `orderFrontRegardless()`, never `makeKeyAndOrderFront`.
final class OverlayPanel: NSPanel {
    /// The 124 × 44 pill with 12 points of transparent padding around it.
    static let pillSize = NSSize(width: 148, height: 68)
    /// Room for up to three lines of live words above the pill.
    static let captionSize = NSSize(width: 420, height: 128)
    /// The window's bottom edge above the visible frame's: with the 12-point padding the pill sits
    /// 24 points above the Dock or the screen's bottom edge.
    static let bottomOffset: CGFloat = 12

    init() {
        super.init(contentRect: NSRect(origin: .zero, size: Self.pillSize),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Operator recording indicator"
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
        hidesOnDeactivate = false
        collectionBehavior = FloatingPanel.collectionBehavior
        isMovable = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Bottom centre of the visible frame of the screen under the pointer (overlay.rs `apply`).
    func placeOnPointerScreen() {
        guard let screen = FloatingPanel.screenUnderPointer() else { return }
        let visible = screen.visibleFrame
        setFrameOrigin(NSPoint(x: (visible.midX - frame.width / 2).rounded(),
                               y: visible.minY + Self.bottomOffset))
    }

    /// Grows or shrinks the window for words, keeping its bottom edge and its centre
    /// (overlay.rs `fit_overlay`).
    func fit(_ size: NSSize) {
        guard abs(frame.width - size.width) >= 0.5 || abs(frame.height - size.height) >= 0.5 else { return }
        let origin = NSPoint(x: (frame.midX - size.width / 2).rounded(), y: frame.minY)
        setFrame(NSRect(origin: origin, size: size), display: false)
    }
}

/// The menu-bar transcription panel's window (history.rs `OperatorMenuPanel`). Non-activating, so
/// opening it neither activates Operator nor leaves a full-screen Space, yet it can become key for
/// Escape, ⌘, and ⌘Q. Like a menu it closes when it stops being key, except within
/// `openingGrace` of opening: the click that opened it can end its key status at once.
final class MenuBarPanel: NSPanel {
    /// Matches Annotator's flyout height limit; smaller screens cap it below their menu bar.
    static let size = NSSize(width: 360, height: 620)
    static let cornerRadius: CGFloat = 16
    /// Keeps the panel open when it loses key status this soon after opening.
    static let openingGrace: TimeInterval = 0.4
    /// Ignores a toggle this soon after the panel closed by losing key status: the click on the
    /// menu-bar icon that closed it would otherwise open it again.
    static let reopenGuard: TimeInterval = 0.3

    private(set) var shownAt: Date?
    private(set) var dismissedAt: Date?
    /// After the panel hides, by any route.
    var onClose: (() -> Void)?
    /// Escape when no menu is open (an open menu takes Escape first and closes itself).
    var onEscape: (() -> Void)?
    /// ⌘, and ⌘Q, which reach a key panel of an inactive app only through here.
    var onKeyEquivalent: ((String) -> Bool)?

    init() {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Operator transcriptions"
        isReleasedWhenClosed = false
        // Transparent: the material and its rounded corners come from the content view.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = FloatingPanel.level
        hidesOnDeactivate = false
        isMovable = false
        collectionBehavior = FloatingPanel.collectionBehavior
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        if let shownAt, Date().timeIntervalSince(shownAt) < Self.openingGrace { return }
        guard isVisible, attachedSheet == nil else { return }
        orderOut(nil)
        dismissedAt = Date()
        onClose?()
    }

    override func cancelOperation(_ sender: Any?) {
        if let onEscape { onEscape() } else { hide() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, let key = event.charactersIgnoringModifiers?.lowercased(),
           onKeyEquivalent?(key) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// True when a toggle now would only repeat the close that just happened.
    var closedJustNow: Bool {
        guard let dismissedAt else { return false }
        return Date().timeIntervalSince(dismissedAt) < Self.reopenGuard
    }

    /// Opens on the screen under the pointer and becomes key without activating Operator.
    func show(under anchor: NSRect?) {
        place(under: anchor)
        shownAt = Date()
        makeKeyAndOrderFront(nil)
    }

    func hide() {
        guard isVisible else { return }
        orderOut(nil)
        onClose?()
    }

    /// Under the status item (or the pointer), clamped 8 points inside the visible frame and 4
    /// points below its top (history.rs `place`).
    private func place(under anchor: NSRect?) {
        guard let screen = FloatingPanel.screenUnderPointer() else { return }
        let visible = screen.visibleFrame
        setContentSize(NSSize(width: Self.size.width, height: min(Self.size.height, visible.height - 24)))
        let margin: CGFloat = 8
        // The status item's own centre when it is on this screen; otherwise the pointer's.
        let centre = anchor.flatMap { NSMouseInRect(NSPoint(x: $0.midX, y: $0.midY), screen.frame, false) ? $0.midX : nil }
            ?? NSEvent.mouseLocation.x
        var x = centre - frame.width / 2
        let minX = visible.minX + margin, maxX = visible.maxX - frame.width - margin
        if maxX >= minX { x = min(max(x, minX), maxX) }
        setFrameOrigin(NSPoint(x: x.rounded(), y: visible.maxY - frame.height - 4))
    }
}
