import SwiftUI
import DesignKit
import OperatorCore
import OperatorPlatform

/// Settings as a page in the main window, as in Vault and the Tauri app (App.tsx 1701–1764):
/// General, Dictation cleanup, Screen context, Operator server, Local API, About.
struct SettingsPage: View {
    @Bindable var model: AppModel

    var body: some View {
        GroupsPage(title: Page.settings.pageTitle, notices: model.notices, scrollTo: scrollTo) {
            EmptyView()
        } content: {
            GeneralGroup(model: model)
            CleanupGroup(model: model).id("cleanup")
            ScreenContextGroup(model: model).id("screen")
            CommandsGroup(model: model).id("commands")
            ServerGroup(model: model).id("server")
            LocalAPIGroup(model: model).id("api")
            AboutGroup(model: model).id("about")
        }
    }

    private var scrollTo: String? {
        #if DEBUG
        return MacDemo.scroll ?? (model.coordinator.openAINotice == nil ? nil : "server")
        #else
        return model.coordinator.openAINotice == nil ? nil : "server"
        #endif
    }
}

/// The version, commit and build date, written into Info.plist when the app is built
/// (`OperatorCommit`, `OperatorBuildDate`; project.yml's "Build info" script, as build.rs set them).
struct BuildInfo {
    var version: String
    var commit: String
    var date: String

    static let current: BuildInfo = {
        let info = Bundle.main.infoDictionary ?? [:]
        return BuildInfo(version: info["CFBundleShortVersionString"] as? String ?? "",
                         commit: info["OperatorCommit"] as? String ?? "unknown",
                         date: info["OperatorBuildDate"] as? String ?? "")
    }()

    /// Shortens full 40-character release commit SHAs to 7 characters while preserving `-dirty`.
    var displayCommit: String {
        RunningBundle.displayCommit(commit)
    }

    /// "Version 0.1.0 · build 786eca0, 2026-10-13" (About.tsx).
    var line: String {
        guard !version.isEmpty else { return "Version unknown" }
        return "Version \(version) · build \(displayCommit)\(date.isEmpty ? "" : ", \(date)")"
    }
}
