import AppKit
import SwiftUI
import DesignKit
import OperatorCore

/// The recording overlay: a small passive pill at the bottom centre of the screen under the
/// pointer (port of overlay.rs and src/overlay/). It never takes focus and never takes clicks.
///
/// Feed it the coordinator's `OverlayState`, either with `follow { coordinator.overlay }` once,
/// or by calling `apply(_:)` on every change. Meter levels go into `levels` (also written by
/// `apply` while recording); they never re-render a view. The coordinator's `OverlayMachine`
/// owns the timing rules (the 250 ms minimum for processing, the generation guard), so this only
/// shows what the state says.
@MainActor
final class OverlayController {
    /// The live meter frames the bars read. The main window's status card may read it too.
    let levels: LevelBuffer
    private let panel = OverlayPanel()
    private let model = OverlayModel()
    private var presentation: UInt64?
    private var read: (@MainActor () -> OverlayState)?

    init(levels: LevelBuffer = LevelBuffer()) {
        self.levels = levels
        let host = NSHostingView(rootView: OverlayView(model: model, levels: levels).kitAppearance())
        // The panel sets its own size; the content must not resize it.
        host.sizingOptions = []
        panel.contentView = host
    }

    /// Shows `state`. Cheap enough for every meter frame: a level only reaches `levels`, and the
    /// view changes only when the phase or the words do.
    func apply(_ state: OverlayState) {
        guard state.isVisible else {
            hide()
            return
        }
        let phase: OverlayModel.Phase = state.phase == .recording ? .recording : .processing
        if phase == .recording {
            levels.push(level: state.level, bands: state.bands)
        } else if model.phase == .recording {
            levels.reset()
        }
        if model.phase != phase { model.phase = phase }
        let text = phase == .recording ? state.text : ""
        if model.text != text { model.text = text }
        let (width, height) = state.size
        panel.fit(NSSize(width: width, height: height))
        #if DEBUG
        if MacDemo.snapshotting { return }
        #endif
        // Each new presentation appears on the screen the pointer is on now.
        if !panel.isVisible || presentation != state.presentation {
            presentation = state.presentation
            panel.placeOnPointerScreen()
            // Never makeKeyAndOrderFront: the app being dictated into keeps its focus.
            panel.orderFrontRegardless()
        }
    }

    /// A meter level while recording: only the bars' buffer changes, no view or panel work.
    func level(_ state: OverlayState) {
        guard state.phase == .recording, model.phase == .recording else { return }
        levels.push(level: state.level, bands: state.bands)
    }

    /// Keeps the overlay in step with an observable state, such as `DictationCoordinator.overlay`.
    /// Reads it now and again after each change, on the main actor.
    func follow(_ read: @escaping @MainActor () -> OverlayState) {
        self.read = read
        track()
    }

    private func track() {
        guard let read else { return }
        let state = withObservationTracking { read() } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
        apply(state)
    }

    private func hide() {
        if model.phase != .hidden { model.phase = .hidden }
        if !model.text.isEmpty { model.text = "" }
        levels.reset()
        if panel.isVisible { panel.orderOut(nil) }
    }

    #if DEBUG
    /// The overlay's window, for snapshots and the Spaces check.
    var window: NSWindow { panel }
    #endif
}

/// What the pill shows. Levels are not here: see `LevelBuffer`.
@MainActor @Observable
final class OverlayModel {
    enum Phase { case hidden, recording, processing }
    var phase: Phase = .hidden
    /// Live words while recording (Stream text); empty shows the pill alone.
    var text = ""
}

/// The pill, and the words above it while Stream text runs. The window is 148 × 68 for the pill
/// alone and 420 × 128 with words; both keep 12 points of padding at the sides and the bottom.
struct OverlayView: View {
    let model: OverlayModel
    let levels: LevelBuffer

    var body: some View {
        VStack(spacing: 8) {
            if !model.text.isEmpty {
                // The latest three lines, as live captions show them: the words grow at the
                // bottom and older lines leave at the top.
                Text(model.text)
                    .font(.kitLabel)
                    .multilineTextAlignment(.center)
                    .modifier(LatestLines(height: OverlayPill.captionLines))
                    .clipped()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .modifier(MaxWidth(OverlayPill.captionWidth))
                    .overlayGlass(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityAddTraits(.updatesFrequently)
            }
            if model.phase != .hidden {
                VoiceBars(phase: model.phase == .recording ? .recording : .processing,
                          level: { [levels] in levels.level })
                    .frame(width: OverlayPill.barsSize.width, height: OverlayPill.barsSize.height)
                    .frame(width: OverlayPill.size.width, height: OverlayPill.size.height)
                    .overlayGlass(Capsule())
                    .accessibilityElement()
                    .accessibilityLabel(model.phase == .recording ? "Recording" : "Transcribing")
            }
        }
        .foregroundStyle(.white)
        .padding([.horizontal, .bottom], 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        // Always dark, as the pill has always been: the overlay floats over every app, light or
        // dark, whatever Operator's appearance. Glass that follows the appearance turned mid-grey
        // over a page of the other appearance (white bars on light grey).
        .environment(\.colorScheme, .dark)
    }
}

enum OverlayPill {
    /// How dark the base over the glass is.
    static let shade = 0.55
    static let size = CGSize(width: 124, height: 44)
    /// The caption's widest, padding included; shorter words make it narrower.
    static let captionWidth: CGFloat = 396
    /// Three lines of the caption's 13-point text.
    static let captionLines = 3 * NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 13)).rounded(.up)
    /// Nineteen 2.5-point bars with 2.5-point gaps, at VoiceMotion's full 29.5-point height.
    static let barsSize = CGSize(width: 19 * 2.5 + 18 * 2.5, height: 29.5)
}

private extension View {
    /// Neutral glass with a dark base laid over it, so white bars and words stay legible over
    /// light and dark pages alike. A glass tint alone left the pill mid-grey over a white page.
    /// The hairline keeps the pill's edge visible over a dark page.
    func overlayGlass(_ shape: some InsettableShape) -> some View {
        background(Color.black.opacity(OverlayPill.shade), in: shape)
            .overlay(shape.strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5))
            .glassEffect(.regular, in: shape)
    }
}

/// Caps the width offered to its content without stretching it, as CSS `max-width` does:
/// `.frame(maxWidth:)` would widen a short caption to the full width.
private struct MaxWidth: ViewModifier {
    let width: CGFloat
    init(_ width: CGFloat) { self.width = width }

    func body(content: Content) -> some View {
        MaxWidthLayout(width: width) { content }
    }
}

private struct MaxWidthLayout: Layout {
    let width: CGFloat

    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(proposal.width ?? width, width), height: proposal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(capped(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: capped(proposal))
    }
}

/// Lets text take the height it needs up to `height`, and keeps its bottom in view beyond that.
private struct LatestLines: ViewModifier {
    let height: CGFloat

    func body(content: Content) -> some View {
        LatestLinesLayout(height: height) { content }
    }
}

private struct LatestLinesLayout: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let size = text.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: min(size.height, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let text = subviews.first else { return }
        let full = ProposedViewSize(width: bounds.width, height: nil)
        let size = text.sizeThatFits(full)
        text.place(at: CGPoint(x: bounds.minX, y: bounds.maxY - size.height), proposal: full)
    }
}
