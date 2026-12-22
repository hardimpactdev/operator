import SwiftUI
import AppKit
import DesignKit
import OperatorCore

/// App-owned review windows outlive the MenuBarExtra and any selected main-window page.
/// Reopening an ID focuses its existing draft; opening another ID never discards that draft.
@MainActor final class TranscriptReviewWindows: NSObject, NSWindowDelegate {
    private(set) var windows: [String: NSWindow] = [:]

    func open(_ id: String, history: TranscriptHistory) {
        if let window = windows[id] { focus(window); return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 740),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Review transcription"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        let host = NSHostingView(rootView: TranscriptReviewHost(history: history, id: id, close: { [weak window] in window?.close() }).kitAppearance().ignoresSafeArea())
        host.sizingOptions = []
        // PageBar owns the title area. AppKit must not add its title-bar safe area
        // to SwiftUI's first presentation (which otherwise grows 740 points to 772).
        host.safeAreaRegions = []
        // AppKit owns the window bounds; SwiftUI fills them without resizing the window
        // during its first layout or when the archive result replaces the loading view.
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 660, height: 740))
        host.frame = content.bounds
        host.autoresizingMask = [.width, .height]
        content.addSubview(host)
        window.contentView = content
        window.setFrame(NSRect(x: 0, y: 0, width: 660, height: 740), display: false)
        windows[id] = window
        window.center()
        focus(window)
    }
    private func focus(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        windows = windows.filter { $0.value !== window }
    }
}

/// Resolve by stable archive ID after pending writes, not a feed index or an assumed newest run.
private struct TranscriptReviewHost: View {
    let history: TranscriptHistory
    let id: String
    let close: () -> Void
    @State private var run: Run?
    @State private var error: String?
    var body: some View {
        #if DEBUG
        let layoutState = run != nil ? "ready" : error != nil ? "error" : "loading"
        #endif
        Group {
            if let run { TranscriptReviewView(history: history, run: run, close: close) }
            else {
                VStack(spacing: 12) {
                    if let error { KitNotice(error, tone: .error) }
                    else { ProgressView("Opening transcription…") }
                }
                .padding(Kit.columnMargin).frame(maxWidth: .infinity, maxHeight: .infinity)
                .kitTopBar { PageBar(title: "Review transcription") { KitToolbarGroup { Button("Done", action: close).keyboardShortcut(.cancelAction) } } }
                .background(Color.kitContent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if DEBUG
        .onGeometryChange(for: TranscriptReviewProbe.Layout.self) { geometry in
            .init(state: layoutState, size: geometry.size)
        } action: { layout in
            if MacDemo.enabled { TranscriptReviewProbe.layouts[id + ":" + layout.state] = layout.size }
        }
        #endif
        .task {
            await history.flush()
            guard let archive = history.archive else { error = history.saveError ?? "Transcription archive unavailable."; return }
            do {
                run = try await Task.detached { try archive.run(id: id) }.value
                #if DEBUG
                if MacDemo.enabled { TranscriptReviewProbe.resolved[id] = run?.id ?? "missing" }
                #endif
                if run == nil { error = "This transcription is no longer in the archive. It may have been deleted." }
            } catch { self.error = "Could not open transcription: \(error)" }
        }
    }
}
