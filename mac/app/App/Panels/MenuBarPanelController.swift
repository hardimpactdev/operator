import AppKit
import SwiftUI
import DesignKit
import os

/// The views the menu-bar panel can show.
enum MenuBarPanelTab: String, Hashable, CaseIterable {
    case transcriptions, commands

    var title: String {
        switch self {
        case .transcriptions: "Transcriptions"
        case .commands: "Commands"
        }
    }
}

/// The panel's state, for its header and the app's content.
@MainActor @Observable
final class MenuBarPanelModel {
    private static let performanceLog = OSLog(subsystem: "com.nckrtl.operator", category: .pointsOfInterest)
    var tab: MenuBarPanelTab = .transcriptions {
        didSet {
            guard tab != oldValue else { return }
            os_signpost(.event, log: Self.performanceLog, name: "PanelTabSwitch", "%{public}@", tab.rawValue)
        }
    }
    /// Shows the Transcriptions/Commands control when voice commands are enabled.
    var showsCommands = false
    var searching = false
    var recording = false
    var availableUpdate: AvailableUpdate?
    var restartingForUpdate = false
    var updateBlockedByDictation = false
    var height = MenuBarPanel.size.height
    var query = ""

    func closeSearch() { query = ""; searching = false }
    /// Bumps each time the panel opens: content may refresh or scroll back to the top on it.
    private(set) var openCount = 0

    func opened() { openCount += 1 }
}

@MainActor
final class MenuBarPanelController {
    struct Actions {
        var openApp: @MainActor () -> Void
        var openSettings: @MainActor () -> Void
        var quit: @MainActor () -> Void
        var restartForUpdate: (@MainActor () -> Void)? = nil
    }

    let model = MenuBarPanelModel()
    var onOpen: (@MainActor () -> Void)?
    private(set) var view = AnyView(EmptyView())
    private weak var nativeWindow: NSWindow?
    private var fixturePanel: MenuBarPanel?
    private var readRecording: (@MainActor () -> Bool)?
    private var readUpdateState: (@MainActor () -> (AvailableUpdate?, Bool, Bool))?
    #if DEBUG
    var quitForCheck: (@MainActor () -> Void)?
    #endif

    init<Content: View>(actions: Actions, statusItem: Bool = true,
                        @ViewBuilder content: @escaping @MainActor (MenuBarPanelTab, String) -> Content) {
        let wrapped = Actions(
            openApp: { [weak self] in self?.close(); actions.openApp() },
            openSettings: { [weak self] in self?.close(); actions.openSettings() },
            quit: actions.quit,
            restartForUpdate: actions.restartForUpdate)
        #if DEBUG
        quitForCheck = wrapped.quit
        #endif
        let model = self.model
        view = AnyView(MenuBarPanelView(model: model, actions: wrapped) { AnyView(content($0, $1)) }
            .kitAppearance()
            .background(MenuBarWindowReader { [weak self] in self?.nativeWindow = $0 })
            .onAppear { [weak self] in self?.opened() }
            .onExitCommand { [weak self] in
                if self?.model.searching == true { self?.model.closeSearch() } else { self?.close() }
            }
            .background {
                Button("Search") { model.searching = true }.keyboardShortcut("f")
                    .opacity(0).frame(width: 0, height: 0)
            })
        #if DEBUG
        if !statusItem {
            let panel = MenuBarPanel()
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            panel.contentView = host
            panel.onEscape = { [weak self] in
                if self?.model.searching == true { self?.model.closeSearch() } else { self?.close() }
            }
            panel.onKeyEquivalent = { key in
                switch key {
                case "f": self.model.searching = true; return true
                case ",": wrapped.openSettings(); return true
                case "q": wrapped.quit(); return true
                default: return false
                }
            }
            fixturePanel = panel
        }
        #endif
    }

    func followRecording(_ read: @escaping @MainActor () -> Bool) {
        readRecording = read
        trackRecording()
    }

    private func trackRecording() {
        guard let readRecording else { return }
        let recording = withObservationTracking { readRecording() } onChange: { [weak self] in
            Task { @MainActor in self?.trackRecording() }
        }
        // The label rebuilds its image on every write, so write only a real change.
        if model.recording != recording { model.recording = recording }
    }

    func followUpdateState(_ read: @escaping @MainActor () -> (AvailableUpdate?, Bool, Bool)) {
        readUpdateState = read
        trackUpdateState()
    }

    private func trackUpdateState() {
        guard let readUpdateState else { return }
        let (update, restarting, blocked) = withObservationTracking { readUpdateState() } onChange: { [weak self] in
            Task { @MainActor in self?.trackUpdateState() }
        }
        if model.availableUpdate != update { model.availableUpdate = update }
        if model.restartingForUpdate != restarting { model.restartingForUpdate = restarting }
        if model.updateBlockedByDictation != blocked { model.updateBlockedByDictation = blocked }
    }

    private func opened() {
        model.height = min(MenuBarPanel.size.height, ((nativeWindow?.screen ?? FloatingPanel.screenUnderPointer())?.visibleFrame.height ?? 700) - 24)
        AppIcons.shared.refresh()
        onOpen?()
        model.opened()
        #if DEBUG
        if ProcessInfo.processInfo.environment["OPERATOR_UI_PANEL_MEASURE"] == "1" {
            print("PANEL_OPEN count=\(model.openCount) host=\(nativeWindow.map { String(describing: type(of: $0)) } ?? "none")")
            fflush(stdout)
        }
        #endif
    }

    var isOpen: Bool { nativeWindow?.isVisible == true }

    func open() {
        #if DEBUG
        if MacDemo.snapshotting { opened(); return }
        if let fixturePanel { fixturePanel.show(under: nil); return }

        #endif
    }

    func close() {
        if let fixturePanel { fixturePanel.hide() } else { nativeWindow?.orderOut(nil) }
    }

    #if DEBUG
    var window: NSWindow { nativeWindow ?? fixturePanel! }
    #endif
}

private struct MenuBarWindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void
    func makeNSView(context: Context) -> NSView { let view = Reader(); view.found = found; return view }
    func updateNSView(_ view: NSView, context: Context) {}
    final class Reader: NSView {
        var found: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if let window { found?(window) } }
    }
}

/// Shared columns for header controls and the icons at each end of a flyout row.
enum MenuBarPanelLayout {
    static let controlWidth = Kit.toolbarGroupHeight + 2
}

/// The panel's content: a header bar (the title, or the Transcriptions/Commands control, and one
/// ⋯ menu) above the app's list, on the popover material.
struct MenuBarPanelView: View {
    @Bindable var model: MenuBarPanelModel
    let actions: MenuBarPanelController.Actions
    let content: @MainActor (MenuBarPanelTab, String) -> AnyView

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if layoutSnapshot {
                    // Layout-only reference: CPU view capture omits the native header material.
                    // Keep the same header and rows, without that compositing effect.
                    VStack(spacing: 0) {
                        header
                        content(model.showsCommands ? model.tab : .transcriptions, model.query)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }.background(Color.kitContent)
                } else {
                    scrollingContent
                }
            }
            if let update = model.availableUpdate, let restart = actions.restartForUpdate {
                Rectangle().fill(Color.kitSeparator).frame(height: 0.5)
                KitNotice(
                    model.updateBlockedByDictation ? "Update ready — finish dictation to restart" : "Update ready",
                    icon: .download,
                    tone: .info
                ) {
                    Button(model.restartingForUpdate ? "Restarting…" : "Restart", action: restart)
                        .buttonStyle(.kit)
                        .disabled(model.restartingForUpdate || model.updateBlockedByDictation)
                }
                .help(update.helpText)
                .padding(.horizontal, Kit.columnMargin)
                .padding(.vertical, Kit.Space.s)
                .background(Color.kitContent)
            }
        }
        .frame(width: MenuBarPanel.size.width, height: model.height)
        .clipShape(RoundedRectangle(cornerRadius: MenuBarPanel.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: MenuBarPanel.cornerRadius, style: .continuous)
                .strokeBorder(Color.kitSeparator, lineWidth: 0.5)
        }
    }

    private var scrollingContent: some View {
        KitTabPages(MenuBarPanelTab.allCases,
                    selection: model.showsCommands ? model.tab : .transcriptions) { tab in
            MenuBarPanelPage(content: content(tab, model.query), headerHeight: headerHeight, query: model.query)
        }
        .background(Color.kitContent)
        .overlay(alignment: .top) {
            header.background { KitHeaderSurface() }
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.kitSeparator).frame(height: 0.5)
                }
        }
    }

    private var headerHeight: CGFloat {
        Kit.containerBarHeight
    }

    // NSView's CPU snapshot renderer cannot rasterize the native header material.
    // This explicit layout reference keeps the shared header and card content.
    private var layoutSnapshot: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["OPERATOR_UI_PANEL_LAYOUT_SNAPSHOT"] == "1"
        #else
        false
        #endif
    }

    /// Search replaces the controls without changing the header or scroll inset.
    private var header: some View {
        Group {
            if model.searching {
                MenuBarPanelSearchField(text: $model.query,
                                       prompt: "Search \(model.showsCommands && model.tab == .commands ? "commands" : "transcriptions")",
                                       onClose: model.closeSearch)
                    .panelCaptureBounds("search-field")
                    .padding(.horizontal, Kit.columnMargin)
                    .frame(height: Kit.containerBarHeight)
            } else {
                controls
            }
        }
    }

    private var controls: some View {
        HStack(spacing: Kit.Space.m) {
            KitToolbarGroup {
                KitToolbarButton(icon: .search, help: "Search (⌘F)") {
                    model.searching = true
                }
            }
            .frame(width: MenuBarPanelLayout.controlWidth)
            .panelCaptureBounds("search")
            if model.showsCommands {
                KitToolbarGroup {
                    KitGlassSegmented(selection: $model.tab,
                                      options: MenuBarPanelTab.allCases.map { ($0, $0.title) })
                        .accessibilityLabel("History")
                        .accessibilityValue(model.tab.title)
                }
                .panelCaptureBounds("history")
                .frame(height: Kit.toolbarGroupHeight)
                .frame(maxWidth: .infinity, alignment: .center)
            } else {
                Text(MenuBarPanelTab.transcriptions.title)
                    .font(.kitTitle)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .accessibilityAddTraits(.isHeader)
            }
            KitToolbarGroup {
                KitToolbarMenu(help: "More") {
                    Button("Open Operator", action: actions.openApp)
                    if let update = model.availableUpdate, let restart = actions.restartForUpdate {
                        Button(model.restartingForUpdate ? "Restarting…" : "Update ready — Restart", action: restart)
                            .disabled(model.restartingForUpdate || model.updateBlockedByDictation)
                            .help(update.helpText)
                    }
                    Button("Settings…", action: actions.openSettings).keyboardShortcut(",", modifiers: .command)
                    Divider()
                    Button("Quit Operator", action: actions.quit).keyboardShortcut("q", modifiers: .command)
                }
            }
            .frame(width: MenuBarPanelLayout.controlWidth)
            .panelCaptureBounds("options")
        }
        .padding(.horizontal, Kit.columnMargin)
        .frame(height: Kit.containerBarHeight)
    }
}

/// A single glass group keeps the field and close button together without an inner divider.
private struct MenuBarPanelSearchField: View {
    @Binding var text: String
    let prompt: String
    let onClose: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        KitToolbarGroup {
            HStack(spacing: Kit.Space.m) {
                HStack(spacing: Kit.Space.m) {
                    KitIconImage(.search, size: 14).foregroundStyle(.secondary)
                    TextField(prompt, text: $text)
                        .textFieldStyle(.plain).font(.kitBody).focused($focused)
                }
                .padding(.leading, 7)
                KitToolbarButton(icon: .close, help: "Close search", action: onClose)
            }
            .frame(height: Kit.toolbarGroupHeight - 4)
        }
        .onAppear { focused = true }
        .background {
            Button("Search") { focused = true }.keyboardShortcut("f")
                .opacity(0).frame(width: 0, height: 0)
        }
        .onExitCommand(perform: onClose)
    }
}

extension View {
    /// Geometry beside desktop captures, in panel points. Absent from shipping builds.
    @ViewBuilder func panelCaptureBounds(_ name: String, enabled: Bool = true) -> some View {
        #if DEBUG
        if enabled, ProcessInfo.processInfo.environment["OPERATOR_UI_PANEL_MEASURE"] == "1" {
            onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                PanelsDemo.captureBounds[name] = rect
                print("PANEL_BOUNDS \(name) \(rect.minX) \(rect.minY) \(rect.width) \(rect.height)")
                fflush(stdout)
            }
        } else { self }
        #else
        self
        #endif
    }
}

/// Each scroll view owns its scroll position. The one interactive header sits above
/// the pages, so switching content never destroys or crossfades the glass segmented control.
private struct MenuBarPanelPage: View {
    let content: AnyView
    let headerHeight: CGFloat
    let query: String
    @State private var scrollPosition = ScrollPosition()

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // As in Annotator: start below the fixed header, then scroll behind its surface.
            .contentMargins(.top, headerHeight, for: .scrollContent)
            .scrollEdgeEffectHidden(true, for: .vertical)
            .kitBottomFade()
            .scrollPosition($scrollPosition)
            .onChange(of: query) { scrollPosition.scrollTo(edge: .top) }
            #if DEBUG
            .task {
                guard let y = ProcessInfo.processInfo.environment["OPERATOR_UI_PANEL_SCROLL"].flatMap(Double.init) else { return }
                try? await Task.sleep(for: .seconds(1))
                scrollPosition.scrollTo(y: y)
            }
            #endif
    }
}
