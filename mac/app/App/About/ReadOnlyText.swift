import SwiftUI
import AppKit
import DesignKit

/// A read-only, selectable text area, `lines` lines high, with a label above it: the
/// screen-context preview and the third-party notices. AppKit's text view scrolls long text (the
/// notices are about 1.4 MB) without laying all of it out as SwiftUI text would.
struct ReadOnlyText: View {
    let label: String
    let text: String
    var lines = 4
    var mono = false
    /// false: the label is for VoiceOver only (the disclosure above already says it).
    var showsLabel = true

    var body: some View {
        VStack(alignment: .leading, spacing: Kit.Space.xs) {
            if showsLabel { Text(label).font(.kitDetail).foregroundStyle(.secondary) }
            ReadOnlyTextView(text: text, mono: mono, label: label)
                .frame(height: CGFloat(lines) * (mono ? 13 : 15) + 2 * ReadOnlyTextView.inset)
                .background(Color.kitTile, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }
}

private struct ReadOnlyTextView: NSViewRepresentable {
    static let inset: CGFloat = 7
    let text: String
    let mono: Bool
    let label: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.isRichText = false
            view.textContainerInset = NSSize(width: 6, height: Self.inset)
            view.textContainer?.lineFragmentPadding = 2
            view.setAccessibilityLabel(label)
        }
        update(scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { update(scroll) }

    private func update(_ scroll: NSScrollView) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let font = mono ? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular) : NSFont.systemFont(ofSize: 12)
        guard view.string != text || view.font != font else { return }
        view.string = text
        view.font = font
        view.textColor = .labelColor
        view.scrollToBeginningOfDocument(nil)
    }
}
