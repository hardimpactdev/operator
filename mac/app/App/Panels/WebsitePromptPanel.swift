import AppKit
import DesignKit
import OperatorCore
import OperatorPlatform
import SwiftUI
import Synchronization

/// The website approval prompt (`ApprovalPrompting`): a DesignKit approval pop-up in a
/// non-activating panel, after Vault's request panels.
///
/// Operator is menu-bar-only, and the person is working in their browser when a page asks. An
/// NSAlert or ordinary window would need Operator to become the active app, which macOS may
/// refuse while the browser is frontmost, and it would take the person out of a full-screen
/// Space. This panel joins every Space (full-screen ones too) above other apps' windows without
/// activating Operator. It never becomes key on its own and has no default button, so a Return
/// or Space typed into the browser cannot approve anything. Escape closes it only after a click
/// made it key. `OriginGate` shows one at a time; the request waits on the main actor's
/// callback, never blocking the main thread.
final class WebsitePrompt: ApprovalPrompting {
    /// Bumped by `cancel()`. An ask that started before a cancel never shows.
    private let generation = Mutex(0)

    func ask(_ ask: ApprovalAsk, timeout: Duration) async -> ApprovalAnswer {
        #if DEBUG || OPERATOR_TEST_HOOKS
        // Debug and test-hook builds answer from OPERATOR_TEST_PROMPT (allow, site or deny) without
        // showing anything; shipped builds ignore it, so an environment variable can never
        // approve a website.
        if let test = ProcessInfo.processInfo.environment["OPERATOR_TEST_PROMPT"] {
            try? await Task.sleep(for: .milliseconds(500))
            return ApprovalAnswer.testHook(test, site: ask.site)
        }
        #endif
        let started = generation.withLock { $0 }
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                guard self.generation.withLock({ $0 }) == started else { continuation.resume(returning: .none); return }
                WebsitePromptPanel.shared.show(ask, timeout: timeout) { continuation.resume(returning: $0) }
            }
        }
    }

    /// Closes the open prompt (the Local API was turned off); its requests then get 403.
    func cancel() {
        generation.withLock { $0 += 1 }
        Task { @MainActor in WebsitePromptPanel.shared.finish(.none) }
    }
}

/// One prompt window at a time. Every way out (a button, the ×, Escape, the timeout, `cancel()`)
/// goes through `finish(_:)`, which answers once and closes the window.
@MainActor
final class WebsitePromptPanel: NSObject, NSWindowDelegate {
    static let shared = WebsitePromptPanel()
    /// Clicks on the answers count only this long after the panel appears, so a click meant for
    /// the page under it cannot land on a button that appeared beneath the pointer.
    static let armDelay: Duration = .milliseconds(600)
    /// Fade in; the panel closes at once.
    static let fadeIn: TimeInterval = 0.1

    private var window: WebsitePromptWindow?
    private var answer: ((ApprovalAnswer) -> Void)?
    private var timer: Task<Void, Never>?

    func show(_ ask: ApprovalAsk, timeout: Duration, answer: @escaping (ApprovalAnswer) -> Void) {
        // OriginGate opens one at a time; a stray second ask replaces nothing and is refused.
        guard self.answer == nil else { answer(.none); return }
        self.answer = answer
        let model = WebsitePromptModel(ask: ask, finish: { [weak self] in self?.finish($0) })
        let window = WebsitePromptWindow(rootView: WebsitePromptView(model: model))
        window.delegate = self
        window.escape = { [weak self] in self?.finish(.none) }
        self.window = window
        window.placeOnPointerScreen()
        window.alphaValue = 0
        // Never makeKey: the browser keeps the keyboard.
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : Self.fadeIn
            window.animator().alphaValue = 1
        }
        timer = Task { [weak self] in
            try? await Task.sleep(for: Self.armDelay)
            guard !Task.isCancelled else { return }
            model.armed = true
            try? await Task.sleep(for: timeout - Self.armDelay)
            guard !Task.isCancelled else { return }
            self?.finish(.none)
        }
    }

    /// Answers the open prompt and closes it. Later calls do nothing.
    func finish(_ result: ApprovalAnswer) {
        timer?.cancel(); timer = nil
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
        let answer = self.answer
        self.answer = nil
        answer?(result)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { finish(.none); return false }
}

/// The prompt's content and its one way to answer.
@MainActor @Observable
final class WebsitePromptModel {
    let ask: ApprovalAsk
    /// False for `WebsitePromptPanel.armDelay` after the panel appears.
    var armed: Bool
    @ObservationIgnored let finish: (ApprovalAnswer) -> Void

    init(ask: ApprovalAsk, armed: Bool = false, finish: @escaping (ApprovalAnswer) -> Void) {
        self.ask = ask
        self.armed = armed
        self.finish = finish
    }
}

/// A titled, non-activating panel like Vault's request panels: frosted window chrome hidden, the
/// SwiftUI view draws the surface. It joins every Space and full-screen app (`FloatingPanel`), and
/// becomes key only when the person clicks it.
final class WebsitePromptWindow: NSPanel {
    var escape: (() -> Void)?

    init<Content: View>(rootView: Content) {
        let host = FirstClickHostingView(rootView: rootView)
        // Measure before turning sizing off: with no sizing options fittingSize is zero. The
        // content does not change while the panel is open, so this one size holds.
        let measured = host.fittingSize
        let size = measured.width > 0 && measured.height > 0 ? measured : NSSize(width: WebsitePromptView.width, height: 240)
        host.sizingOptions = []
        host.safeAreaRegions = []
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "Website access"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        isRestorable = false
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        level = FloatingPanel.level
        collectionBehavior = FloatingPanel.collectionBehavior
        animationBehavior = .none
        host.frame = NSRect(origin: .zero, size: size)
        contentView = host
        host.wantsLayer = true
        host.layer?.cornerRadius = KitPopup.cornerRadius
        host.layer?.masksToBounds = true
        setContentSize(size)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Escape reaches the panel only while it is key, that is after the person clicked it.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53 {
            if !event.isARepeat { escape?() }
            return
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) { escape?() }

    /// Where Vault's request panels open (`NSWindow.center()`: centred across, a third of the
    /// free height above the panel), on the screen that holds the pointer.
    func placeOnPointerScreen() {
        guard let screen = FloatingPanel.screenUnderPointer() else { center(); return }
        let visible = screen.visibleFrame
        let size = frame.size
        let x = (visible.midX - size.width / 2).rounded()
        let y = (visible.minY + (visible.height - size.height) * 2 / 3).rounded()
        setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: false)
        #if DEBUG
        FileHandle.standardError.write(Data("Website prompt frame \(frame) on \(visible)\n".utf8))
        #endif
    }
}

/// A click on an inactive app's panel acts at once instead of only focusing the panel.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The prompt (DESIGN "Pop-up windows", approval pop-ups): Operator's app icon, the host, what the
/// page wants and its full origin, then Deny and Always allow, with "Allow all of <site>" as a
/// quiet link under them.
struct WebsitePromptView: View {
    let model: WebsitePromptModel
    static let width: CGFloat = 360
    /// Vault's request panels: the visible gap above the icon art equals the gap from the art to
    /// the title's capitals.
    static let topPadding: CGFloat = 21
    static let sidePadding: CGFloat = 20
    static let bottomPadding: CGFloat = 20

    var body: some View {
        let ask = model.ask
        VStack(spacing: 0) {
            OperatorAppIcon(size: 52).padding(.bottom, 18)
            // One line: the full origin follows. A long host shrinks a little, then truncates
            // in the middle, so its start and its domain both stay readable.
            Text(verbatim: ask.host)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.8).truncationMode(.middle)
                .help(ask.host)
                .accessibilityIdentifier("website-prompt-host")
            Text(verbatim: "wants to \(ask.action)")
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 5)
            Text(verbatim: ask.origin)
                .font(.kitDetail).foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .lineLimit(2).truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.top, 3)
                .accessibilityLabel(Text(verbatim: "From \(ask.origin)"))
            actions.padding(.top, 22)
        }
        .padding(.horizontal, Self.sidePadding)
        .padding(.top, Self.topPadding).padding(.bottom, Self.bottomPadding)
        .frame(width: Self.width).fixedSize(horizontal: false, vertical: true)
        // The centred column leaves the top-right corner to the close control.
        .overlay(alignment: .topTrailing) {
            KitPopupCloseButton { model.finish(.none) }.padding(KitPopupCloseButton.cornerInset)
        }
        .kitPopupSurface()
        .kitAppearance()
    }

    /// No Return default and no Escape button: keys meant for the browser must not answer.
    private var actions: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Button("Deny") { model.finish(.deny) }
                    .buttonStyle(.kitSecondary)
                    .accessibilityIdentifier("website-prompt-deny")
                Button("Always allow") { model.finish(.allow) }
                    .buttonStyle(.kitPrimary)
                    .accessibilityIdentifier("website-prompt-allow")
            }
            if let site = model.ask.site {
                Button { model.finish(.allowSite(site)) } label: {
                    Text(verbatim: "Allow all of \(site)").lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain).font(.kitDetail).foregroundStyle(.secondary)
                .help("Also allows every subdomain of \(site)")
                .accessibilityIdentifier("website-prompt-allow-site")
            }
        }
        .frame(maxWidth: .infinity)
        // Not disabled: the buttons keep their look while they wait to accept clicks.
        .allowsHitTesting(model.armed)
    }
}

/// Operator's own app icon (the bundle's `icon.icns`, full-bleed artwork) in the system's icon
/// shape. `NSWorkspace.icon(forFile:)` masks it in light mode but returns the bare white square in
/// dark mode, so the shape is applied here, as `KitAppIconTile` previews it. Each app owns its
/// marks: never redraw it.
struct OperatorAppIcon: View {
    /// The frame, as Vault's request icon: 52 pt with the tile inset like a system icon.
    var size: CGFloat
    private var tile: CGFloat { (size * 0.81).rounded() }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: tile * 0.225, style: .continuous)
        Image(nsImage: Self.image)
            .resizable().interpolation(.high).scaledToFill()
            .frame(width: tile, height: tile)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.12), radius: tile * 0.035, y: tile * 0.025)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    @MainActor static let image: NSImage = Bundle.main.image(forResource: "icon")
        ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
}

#if DEBUG
/// Snapshots and demos: the prompt for a made-up request (`OPERATOR_UI_WEBSITE_PROMPT`).
@MainActor
enum WebsitePromptDemo {
    /// `default`, `long` (a long host and site) or `local` (no site).
    static func ask(_ variant: String) -> ApprovalAsk {
        switch variant {
        case "long":
            ApprovalAsk(origin: "https://review-environment-4821.preview.internal-tools.example-company.org:8443",
                        host: "review-environment-4821.preview.internal-tools.example-company.org",
                        action: "start dictation", site: "internal-tools.example-company.org")
        case "local":
            ApprovalAsk(origin: "http://localhost:5173", host: "localhost", action: "read the status", site: nil)
        default:
            ApprovalAsk(origin: "http://prompt-check.example.org:8123", host: "prompt-check.example.org",
                        action: "start dictation", site: "example.org")
        }
    }

    static func view(_ variant: String) -> WebsitePromptView {
        WebsitePromptView(model: WebsitePromptModel(ask: ask(variant), armed: true, finish: { _ in }))
    }
}
#endif
