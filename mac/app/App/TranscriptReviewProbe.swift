#if DEBUG
import AppKit
import SwiftUI
import ScreenCaptureKit
import OperatorCore

/// Isolated integration acceptance: the real MenuBarExtra, mouse dispatch and archive review host.
/// No helpers, global clicks, Accessibility grants or writes to the user's clipboard.
@MainActor enum TranscriptReviewProbe {
    static var output: String? { ProcessInfo.processInfo.environment["OPERATOR_UI_REVIEW_PROBE"] }
    static let clipboard = NSPasteboard.withUniqueName()
    static var rowActions: [String: (copy: () -> Void, review: () -> Void)] = [:]
    static var resolved: [String: String] = [:]

    struct Layout: Equatable { let state: String; let size: CGSize }
    static var layouts: [String: CGSize] = [:]
    static var reviewSizes: [String: CGSize] = [:]

    /// Entered from the normal SwiftUI App's main window, never the snapshot bootstrap.
    static func startLifecycle() {
        guard MacDemo.enabled, !MacDemo.snapshotting,
              let folder = ProcessInfo.processInfo.environment["OPERATOR_UI_REVIEW_GEOMETRY"] else { return }
        Task {
            do {
                try await Task.sleep(for: .milliseconds(500))
                let model = AppModel.shared
                DemoStorage.require(model.window?.isVisible == true && model.services == nil,
                                    "Lifecycle probe needs the normal isolated App window")
                DemoStorage.require(model.store?.folder == DemoStorage.data.appending(path: "state"), "Lifecycle storage is not isolated")
                for (id, state) in [("review-fixture", "ready"), ("deleted-fixture", "error")] {
                    model.reviewWindows.open(id, history: model.history)
                    guard let window = model.reviewWindows.windows[id] else { DemoStorage.fail("No review window") }
                    try await Task.sleep(for: .seconds(1))
                    guard let host = window.contentView else { DemoStorage.fail("No review host") }
                    print("REVIEW_LIFECYCLE \(id) window=\(window.frame.size) host=\(host.bounds.size) root=\(String(describing: layouts[id + ":" + state])) safeArea=\(host.safeAreaInsets)")
                    fflush(stdout)
                    try await capture(window, path: folder + "/" + state + ".png")
                    DemoStorage.require(window.isKeyWindow && NSApp.isActive, "Review lifecycle window is not active")
                    DemoStorage.require(window.frame.size == NSSize(width: 660, height: 740), "First presentation changed review size")
                    DemoStorage.require(layouts[id + ":loading"] == host.bounds.size, "Loading does not fill host")
                    DemoStorage.require(layouts[id + ":" + state] == host.bounds.size, "Resolved review does not fill host")
                    if state == "ready" { DemoStorage.require(reviewSizes[id] == host.bounds.size, "Review scroll surface does not fill host") }
                    // A later AppKit frame adjustment must never reveal an unfilled strip.
                    var frame = window.frame; frame.size.height = 772
                    window.setFrame(frame, display: true)
                    try await Task.sleep(for: .milliseconds(300))
                    DemoStorage.require(layouts[id + ":" + state] == host.bounds.size && host.bounds.height == 772,
                                        "Review does not follow the available host bounds")
                    if state == "ready" { DemoStorage.require(reviewSizes[id] == host.bounds.size, "Review scroll surface did not grow with host") }
                    window.close()
                }
                print("REVIEW_LIFECYCLE_PASS normal_app=true loading=true ready=true missing=true frame=660x740 fills_changed_host=true")
                fflush(stdout)
                NSApp.terminate(nil)
            } catch { DemoStorage.fail("Review lifecycle probe failed: \(error)") }
        }
    }

    static func start(_ controller: MenuBarPanelController) {
        guard let output, MacDemo.enabled else { return }
        Task {
            do {
                try await Task.sleep(for: .seconds(1))
                @MainActor func button(_ view: NSView) -> NSStatusBarButton? {
                    if let button = view as? NSStatusBarButton { return button }
                    return view.subviews.compactMap { button($0) }.first
                }
                guard let status = NSApp.windows.compactMap({ $0.contentView.flatMap { button($0) } }).first else {
                    DemoStorage.fail("Review probe could not find this process's menu-bar button")
                }
                status.performClick(nil)
                try await Task.sleep(for: .seconds(2))
                DemoStorage.require(controller.isOpen, "Native MenuBarExtra did not open")
                let menu = controller.window
                DemoStorage.require(!(menu is MenuBarPanel), "Review probe must use the real MenuBarExtra host")
                print("REVIEW_MENU_HOST \(type(of: menu))")
                try await capture(menu, path: output + "/menu.png")
                guard let target = PanelsDemo.captureBounds["trailing-transcription-review-fixture"],
                      let text = PanelsDemo.captureBounds["text-transcription-review-fixture"] else {
                    DemoStorage.fail("Exact row's review/copy targets did not render")
                }
                click(menu, rect: text)
                try await Task.sleep(for: .milliseconds(250))
                DemoStorage.require(PanelsDemo.copiedText == "Send Nick the report. Use 100% of the 3 TB drive.", "Row copy selected the wrong text")
                DemoStorage.require(clipboard.string(forType: .string) == PanelsDemo.copiedText, "Row copy missed private test clipboard")
                DemoStorage.require(AppModel.shared.reviewWindows.windows.isEmpty, "Copy opened review")
                try await capture(menu, path: output + "/menu-copied.png")
                PanelsDemo.copiedText = nil
                let changeCount = clipboard.changeCount
                click(menu, rect: target)
                try await Task.sleep(for: .seconds(2))
                let model = AppModel.shared
                guard let review = model.reviewWindows.windows["review-fixture"] else { DemoStorage.fail("Review opened the wrong record") }
                DemoStorage.require(PanelsDemo.copiedText == nil && clipboard.changeCount == changeCount, "Review also copied")
                controller.close()
                try await Task.sleep(for: .milliseconds(300))
                DemoStorage.require(!controller.isOpen && review.isVisible && review.isKeyWindow, "Review did not survive menu dismissal with focus")
                DemoStorage.require(model.services == nil && model.store?.folder == DemoStorage.data.appending(path: "state"), "Probe escaped isolation")
                model.reviewWindows.open("review-fixture", history: model.history)
                DemoStorage.require(model.reviewWindows.windows.count == 1 && model.reviewWindows.windows["review-fixture"] === review, "Reopen replaced the draft window")
                try await capture(review, path: output + "/review-from-menu.png")
                // These IDs are intentionally absent from the bounded flyout.
                model.reviewWindows.open("archive-only", history: model.history)
                try await Task.sleep(for: .milliseconds(500))
                guard let older = model.reviewWindows.windows["archive-only"] else { DemoStorage.fail("Older archive route missing") }
                try await capture(older, path: output + "/review-older.png")
                older.close()
                model.reviewWindows.open("deleted-fixture", history: model.history)
                try await Task.sleep(for: .milliseconds(500))
                guard let missing = model.reviewWindows.windows["deleted-fixture"] else { DemoStorage.fail("Missing-record host missing") }
                try await capture(missing, path: output + "/review-missing.png")
                missing.close(); review.close()
                DemoStorage.require(model.reviewWindows.windows.isEmpty, "Closed review windows retained")
                print("REVIEW_UI_PROBE_PASS exact_row=true copy_only=true review_only=true menu_dismissed=true focused=true reused_draft=true archive_lookup=true missing_record=true")
                fflush(stdout)
                clipboard.releaseGlobally()
                DemoStorage.cleanUp()
                NSApp.terminate(nil)
            } catch { DemoStorage.fail("Review UI probe failed: \(error)") }
        }
    }
    /// Invoke the exact closures bound to the rendered row buttons. This proves callback
    /// routing and archive lookup, but not hit testing, keyboard focus or active menu interaction.
    static func actions(_ menu: NSWindow) async throws {
        guard output != nil else { return }
        func press(_ id: String) {
            guard let actions = rowActions["review-fixture"] else { DemoStorage.fail("Rendered row did not bind its actions") }
            if id.hasPrefix("copy-") { actions.copy() } else { actions.review() }
        }
        let model = AppModel.shared
        press("copy-transcription-review-fixture")
        try await Task.sleep(for: .milliseconds(100))
        DemoStorage.require(PanelsDemo.copiedText == "Send Nick the report. Use 100% of the 3 TB drive.", "Copy selected wrong record")
        DemoStorage.require(model.reviewWindows.windows.isEmpty, "Copy opened review")
        let count = clipboard.changeCount
        PanelsDemo.copiedText = nil
        press("review-transcription-review-fixture")
        try await Task.sleep(for: .milliseconds(500))
        guard let review = model.reviewWindows.windows["review-fixture"] else { DemoStorage.fail("Review selected wrong record") }
        DemoStorage.require(PanelsDemo.copiedText == nil && clipboard.changeCount == count, "Review also copied")
        DemoStorage.require(resolved["review-fixture"] == "review-fixture", "Host loaded the wrong archive record")
        menu.orderOut(nil)
        DemoStorage.require(model.reviewWindows.windows["review-fixture"] === review, "Menu dismissal discarded review host")
        model.reviewWindows.open("review-fixture", history: model.history)
        DemoStorage.require(model.reviewWindows.windows.count == 1 && model.reviewWindows.windows["review-fixture"] === review, "Reopen replaced draft host")
        for id in ["archive-only", "deleted-fixture"] {
            model.reviewWindows.open(id, history: model.history)
            try await Task.sleep(for: .milliseconds(500))
            DemoStorage.require(resolved[id] == (id == "archive-only" ? id : "missing"), "Archive lookup did not resolve honestly")
            guard let window = model.reviewWindows.windows[id], let view = window.contentView,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { DemoStorage.fail("Missing lookup host") }
            view.layoutSubtreeIfNeeded(); view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output! + "/\(id)-layout.png"))
            window.close()
        }
        review.close()
        DemoStorage.require(model.reviewWindows.windows.isEmpty, "Closed hosts retained")
        print("REVIEW_ACTION_PROBE_PASS exact_row=true copy_only=true review_only=true host_survives_menu=true reused_host=true; rendered button callbacks, NOT hit testing or active MenuBarExtra interaction")
        fflush(stdout)
        clipboard.releaseGlobally()
    }
    private static func click(_ window: NSWindow, rect: CGRect) {
        let point = NSPoint(x: rect.midX, y: window.frame.height - rect.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { DemoStorage.fail("No mouse event") }
            window.sendEvent(event)
        }
    }
    private static func capture(_ window: NSWindow, path: String) async throws {
        DemoStorage.require(window.isVisible, "Cannot capture a hidden review fixture")
        let content = try await SCShareableContent.currentProcess
        guard let own = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            DemoStorage.fail("Review fixture absent from current-process windows")
        }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * 2); config.height = Int(window.frame.height * 2)
        config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: own), configuration: config)
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { DemoStorage.fail("No capture data") }
        try data.write(to: URL(fileURLWithPath: path))
    }
}
#endif
