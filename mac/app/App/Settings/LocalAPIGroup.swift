import SwiftUI
import DesignKit
import OperatorCore
import OperatorPlatform

// MARK: Local API

/// Settings → Local API (App.tsx 1757–1761 and `src/ApiWebsites.tsx`): the switch with the URL,
/// the Port, asking when an unknown website wants access, the allowed websites, and recent
/// website activity, refreshed every 2 s while the page shows so the prompt's answers appear.
struct LocalAPIGroup: View {
    @Bindable var model: AppModel
    @State private var websitesOpen = LocalAPIGroup.websitesStartOpen
    @State private var portDraft = ""
    @State private var portError: String?
    @FocusState private var editingPort: Bool
    /// The activity's "5 min ago" moves on with each refresh.
    @State private var now = WebsiteActivityLog.nowMilliseconds()

    var body: some View {
        let status = model.localAPI
        let enabled = status?.enabled == true
        VStack(alignment: .leading, spacing: 22) {
            KitGroup(LocalAPISettings.title) {
                KitRow(LocalAPISettings.title, detail: enabled ? status?.url : LocalAPISettings.offDetail) {
                    KitSwitch(LocalAPISettings.title, isOn: Binding(get: { enabled }, set: { model.setLocalAPI($0) }))
                        .disabled(model.localAPIBusy || status == nil)
                }
                if enabled, let status {
                    KitRow("Port", detail: LocalAPISettings.portDetail(error: portError, defaultPort: status.defaultPort)) {
                        KitTextField(String(status.defaultPort), text: $portDraft)
                            .focused($editingPort)
                            .frame(width: 84)
                            .disabled(model.localAPIBusy)
                            .accessibilityLabel("Local API port")
                            .onSubmit(commitPort)
                            .onChange(of: editingPort) { _, editing in if !editing { commitPort() } }
                            .onChange(of: portDraft) { _, text in
                                let digits = LocalAPISettings.portDraft(text)
                                if digits != text { portDraft = digits }
                            }
                    }
                    if let websites = model.websites {
                        KitRow(LocalAPISettings.askTitle, detail: websites.askDetail) {
                            KitSwitch(LocalAPISettings.askTitle, isOn: Binding(get: { websites.overview.ask }, set: { websites.setAsk($0) }))
                        }
                        KitDisclosure(LocalAPISettings.allowedTitle, detail: "Manage which websites can use dictation.", isExpanded: $websitesOpen) {
                            AllowedWebsites(websites: websites)
                        }
                    }
                }
            }
            if enabled, let websites = model.websites {
                RecentWebsites(websites: websites, now: now)
            }
        }
        .onAppear {
            portDraft = status.map { String($0.port) } ?? ""
            model.websites?.refresh()
        }
        .onChange(of: model.localAPI?.port) { _, port in if !editingPort, let port { portDraft = String(port) } }
        .task(id: enabled) {
            guard enabled, let websites = model.websites else { return }
            while !Task.isCancelled {
                websites.refresh()
                now = WebsiteActivityLog.nowMilliseconds()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private static var websitesStartOpen: Bool {
        #if DEBUG
        MacDemo.expands("websites")
        #else
        false
        #endif
    }

    /// Moves the API at once; an empty field restores the default (App.tsx `choosePort`).
    private func commitPort() {
        guard let status = model.localAPI else { return }
        switch LocalAPISettings.portChange(draft: portDraft, current: status.port, defaultPort: status.defaultPort) {
        case .unchanged:
            portDraft = String(status.port)
            portError = nil
        case .invalid(let message):
            portError = message
            portDraft = String(status.port)
        case .move(let port):
            Task {
                portError = await model.setLocalAPIPort(port)
                portDraft = String(model.localAPI?.port ?? status.port)
            }
        }
    }
}

/// The allowlist and its editor, revealed inside the Local API disclosure.
private struct AllowedWebsites: View {
    @Bindable var websites: ApiWebsitesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AddWebsiteRow(websites: websites)
            if let empty = websites.allowedDetail {
                Divider().padding(.horizontal, Kit.rowInset)
                KitRow(empty) { EmptyView() }
            }
            ForEach(websites.overview.allowed, id: \.entry) { item in
                Divider().padding(.horizontal, Kit.rowInset)
                KitRow(item.entry, detail: item.detail) {
                    KitIconButton(.close, help: "Remove") { websites.remove(item.entry) }
                        .accessibilityLabel("Remove \(item.entry)")
                }
            }
        }
        .padding(.horizontal, -Kit.rowInset)
        Text(LocalAPISettings.footer())
            .font(.kitDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Websites that asked since launch; their activity remains visible independently of the allowlist.
private struct RecentWebsites: View {
    @Bindable var websites: ApiWebsitesModel
    let now: Int64

    var body: some View {
        if let detail = websites.activityDetail {
            KitGroup(LocalAPISettings.recentTitle, footer: detail) {
                ForEach(websites.activityRows(now: now)) { row in
                    KitRow(row.origin, detail: row.detail) {
                        if row.offersAllow {
                            Button("Allow") { websites.add(row.origin) }
                                .buttonStyle(.kit)
                                .accessibilityLabel("Allow \(row.origin)")
                        }
                    }
                }
            }
            .id("recent")
        }
    }
}

/// An origin, a host or a pattern; Return or Add saves it, and the line below says why not.
private struct AddWebsiteRow: View {
    @Bindable var websites: ApiWebsitesModel

    var body: some View {
        VStack(alignment: .leading, spacing: Kit.Space.s) {
            HStack(spacing: Kit.Space.s) {
                KitTextField(LocalAPISettings.inputPrompt, text: $websites.draft)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Website to allow")
                    .onSubmit { if websites.canAdd { websites.add(websites.draft) } }
                if let hint = websites.offeredHint {
                    Button("Add \(hint)") { websites.add(hint) }.buttonStyle(.kit)
                }
                Button("Add") { websites.add(websites.draft) }
                    .buttonStyle(.kit)
                    .disabled(!websites.canAdd)
                    .accessibilityLabel("Add website")
            }
            Text(websites.inputDetail)
                .font(.kitDetail)
                .foregroundStyle(websites.error.isEmpty ? Color.secondary : Color.kitErrorText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Kit.rowInset)
        .padding(.vertical, 12)
    }
}

extension AppModel {
    /// Settings → Local API → Port: the running API moves at once; a port in use changes nothing.
    /// Returns why it failed.
    func setLocalAPIPort(_ port: UInt16) async -> String? {
        guard let services else {
            localAPI?.port = port
            localAPI?.url = "http://127.0.0.1:\(port)"
            return nil
        }
        localAPIBusy = true
        defer { localAPIBusy = false }
        do throws(ControlError) {
            localAPI = try await services.localAPI.setPort(port)
            localAPIError = nil
            return nil
        } catch {
            return error.message
        }
    }
}
