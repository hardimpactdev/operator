import SwiftUI
import DesignKit
import OperatorCore
import OperatorPlatform

/// The installed apps for the app chooser (`InstalledApps`, scanned off the main thread once and
/// again after its five-minute cache).
@MainActor @Observable
final class InstalledAppList {
    static let shared = InstalledAppList()

    private(set) var apps: [AppRef] = []
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var loaded: Date?

    /// Apps recently dictated in first, then the installed apps by name (`AppChoices.choices`).
    func choices(recent runs: [Run]) -> [AppRef] {
        load()
        return AppChoices.choices(recent: runs, installed: apps)
    }

    private func load() {
        if loading { return }
        if let loaded, Date().timeIntervalSince(loaded) < InstalledApps.cacheSeconds { return }
        loading = true
        Task.detached(priority: .utility) {
            let list = InstalledApps.shared.list().map(\.ref)
            await MainActor.run {
                self.apps = list
                self.loading = false
                self.loaded = Date()
            }
        }
    }
}

/// Up to three app icons, overlapping; with more apps, two icons and how many are left ("+3") as
/// quiet text after a small gap (a backed "+N" over the last icon read as if it
/// cut that icon off). `ring` is the colour behind the stack, drawn around each icon so the overlap
/// reads.
struct AppStack<Ring: View>: View {
    let ids: [String]
    var names: [String: String] = [:]
    var size: CGFloat = 16
    @ViewBuilder var ring: Ring

    var body: some View {
        if !ids.isEmpty {
            let shown = ids.count > 3 ? Array(ids.prefix(2)) : ids
            HStack(spacing: 3) {
                HStack(spacing: -size * 0.28) {
                    ForEach(shown, id: \.self) { id in
                        AppIconTile(appId: id, appName: names[id], size: size, fallback: .desktop)
                            .padding(1.5)
                            .background { ring.clipShape(RoundedRectangle(cornerRadius: size * 0.26 + 1.5, style: .continuous)) }
                            .help(names[id] ?? id)
                    }
                }
                if ids.count > 3 {
                    Text(verbatim: "+\(ids.count - 2)")
                        .font(.system(size: max(10, size * 0.69), weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .frame(height: size + 3)
                        .help(ids.dropFirst(2).map { names[$0] ?? $0 }.joined(separator: ", "))
                }
            }
            .accessibilityElement()
            .accessibilityLabel(ids.map { names[$0] ?? $0 }.joined(separator: ", "))
        }
    }
}

/// The chosen apps (each can be removed), then a search that adds one (DictionaryEditor.tsx
/// `AppPicker`): four apps are offered without a search, eight with one; Return adds the first.
/// The word popover and Settings → Apps with paragraphs and lists use it.
struct AppsChooser: View {
    @Binding var chosen: [AppRef]
    @Binding var query: String
    let choices: [AppRef]
    var focusSearch = true
    @FocusState private var searching: Bool

    init(chosen: Binding<[AppRef]>, query: Binding<String>, choices: [AppRef], focusSearch: Bool = true) {
        _chosen = chosen
        _query = query
        self.choices = choices
        self.focusSearch = focusSearch
    }

    var body: some View {
        let offered = AppChoices.offered(choices, chosen: chosen.map(\.id), query: query)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(chosen, id: \.id) { app in
                AppChoiceRow(app: app, icon: .close, help: "Remove \(app.name)") {
                    chosen.removeAll { $0.id == app.id }
                }
            }
            Text("Add app")
                .font(.kitSection).foregroundStyle(.secondary)
                .padding(.horizontal, Kit.rowInset)
                .padding(.top, chosen.isEmpty ? 4 : 10)
                .padding(.bottom, 6)
            search(first: offered.first)
            ForEach(offered, id: \.id) { app in
                AppChoiceRow(app: app, icon: .plus, help: "Add \(app.name)", wholeRow: true) { add(app) }
            }
            if offered.isEmpty {
                Text(choices.isEmpty ? "Looking for apps…" : "No apps match “\(query.trimmingCharacters(in: .whitespaces))”.")
                    .font(.kitDetail).foregroundStyle(.tertiary)
                    .padding(.horizontal, Kit.rowInset)
                    .frame(height: 30)
            }
        }
        .onAppear { if focusSearch { searching = true } }
    }

    private func add(_ app: AppRef) {
        chosen.append(app)
        query = ""
    }

    private func search(first: AppRef?) -> some View {
        HStack(spacing: 5) {
            KitIconImage(.search, size: 11).foregroundStyle(.tertiary)
            TextField("Search apps", text: $query)
                .textFieldStyle(.plain)
                .font(.kitLabel)
                .focused($searching)
                .onSubmit { if let first { add(first) } }
            if !query.isEmpty {
                Button { query = "" } label: { KitIconImage(.clear, size: 11) }
                    .buttonStyle(.plain).foregroundStyle(.tertiary)
                    .help("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(Color.kitHover, in: RoundedRectangle(cornerRadius: Kit.Radius.control + 1, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Kit.Radius.control + 1, style: .continuous)
                .strokeBorder(searching ? Color.primary.opacity(0.22) : Color.kitSeparator, lineWidth: searching ? 1 : 0.5)
        }
        .padding(.horizontal, Kit.rowInset - 4)
        .padding(.bottom, 4)
    }
}

/// One app in the chooser: its icon and name, and an action at the trailing edge (remove, add).
/// `wholeRow` makes the row the button.
struct AppChoiceRow: View {
    let app: AppRef
    let icon: KitIcon
    let help: String
    var wholeRow = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        if wholeRow {
            Button(action: action) { content(actionHovered: hovering) }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .help(help)
                .accessibilityLabel(help)
        } else {
            content(actionHovered: false)
        }
    }

    private func content(actionHovered: Bool) -> some View {
        HStack(spacing: 9) {
            AppIconTile(appId: app.id, appName: app.name, size: 20, fallback: .desktop)
            Text(verbatim: app.name).font(.kitLabel).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if wholeRow {
                KitIconImage(icon, size: 11).foregroundStyle(hovering ? .secondary : .tertiary).frame(width: 22, height: 22)
            } else {
                KitIconButton(icon, help: help, size: 11, action: action)
            }
        }
        .padding(.horizontal, Kit.rowInset)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: Kit.Radius.control, style: .continuous)
            .fill(hovering ? Color.kitHover : .clear).padding(.horizontal, 4))
        .contentShape(Rectangle())
    }
}

/// A row button with the chosen apps' icons that opens the chooser in a popover (Settings →
/// Apps with paragraphs and lists; DictionaryEditor.tsx `AppsChooser`).
struct AppsChooserButton: View {
    @Binding var apps: [AppRef]
    let runs: [Run]
    let label: String
    var disabled = false
    /// Opens the popover once the window is up (the demo's snapshots).
    var openOnAppear = false
    @State private var open = false
    @State private var query = ""

    init(apps: Binding<[AppRef]>, runs: [Run], label: String, disabled: Bool = false, openOnAppear: Bool = false) {
        _apps = apps
        self.runs = runs
        self.label = label
        self.disabled = disabled
        self.openOnAppear = openOnAppear
    }

    var body: some View {
        let names = Dictionary(apps.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        Button { open.toggle() } label: {
            HStack(spacing: 7) {
                AppStack(ids: apps.map(\.id), names: names, size: 16) { ZStack { Color.kitSurface; Color.kitRaised } }
                Text(apps.isEmpty ? "Choose apps" : "\(apps.count) app\(apps.count == 1 ? "" : "s")")
            }
        }
        .buttonStyle(.kit)
        .disabled(disabled)
        .accessibilityLabel(label)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(.kitTitle)
                    .padding(.horizontal, Kit.rowInset).padding(.top, Kit.rowInset).padding(.bottom, 8)
                AppsChooser(chosen: $apps, query: $query, choices: InstalledAppList.shared.choices(recent: runs))
                PopoverFooter {
                    Spacer()
                    Button("Done") { open = false }.buttonStyle(.kitPrimary).keyboardShortcut(.defaultAction)
                }
            }
            .frame(width: 280)
            .onDisappear { query = "" }
        }
        .task {
            guard openOnAppear else { return }
            try? await Task.sleep(for: .seconds(1.0))
            open = true
        }
    }
}

/// Debug builds: OPERATOR_UI_APPS_CHOOSER=1 opens Settings → Apps with paragraphs and lists' chooser.
enum AppsChooserDemo {
    @MainActor static var open: Bool {
        #if DEBUG
        MacDemo.enabled && !MacDemo.snapshotting && ProcessInfo.processInfo.environment["OPERATOR_UI_APPS_CHOOSER"] == "1"
        #else
        false
        #endif
    }
}

/// A popover's footer: a hairline, then its actions.
struct PopoverFooter<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.kitSeparator).frame(height: 0.5)
            HStack(spacing: Kit.Space.m) { content }
                .padding(.horizontal, Kit.rowInset)
                .padding(.vertical, 10)
        }
        .padding(.top, 6)
    }
}
