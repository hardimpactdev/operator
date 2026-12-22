import SwiftUI
import DesignKit

@main
struct OperatorApp: App {
    @State private var notes: NotesStore
    @State private var dictionary: DictionaryStore
    @State private var dictation: Dictation
    @State private var pairing: PairingLink?
    @State private var pairingNotice: String?
    @State private var pairingBusy = false
    @Environment(\.scenePhase) private var scenePhase

    init() {
        _ = Shared.dataFolder // Validate entitlements before touching preferences or state.
        UserDefaults.standard.register(defaults: [
            OperatorServer.phrasePauseKey: 0.25,
        ])
        // 0.8 s was the old default. Move that once, and leave a value someone chose.
        if !UserDefaults.standard.bool(forKey: "dictation.pauseMigrated250") {
            let saved = UserDefaults.standard.object(forKey: OperatorServer.phrasePauseKey) as? Double
            if saved == nil || saved == 0.8 {
                UserDefaults.standard.set(0.25, forKey: OperatorServer.phrasePauseKey)
            }
            UserDefaults.standard.set(true, forKey: "dictation.pauseMigrated250")
        }
        Shared.defaults.register(defaults: [Shared.Key.streamPhrases: true])
        RecordingLive.removeLegacyDefaults()
        Self.importServerFile()
        let notes = NotesStore()
        _notes = State(initialValue: notes)
        _dictionary = State(initialValue: DictionaryStore())
        _dictation = State(initialValue: Dictation(notes: notes))
    }

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-recordingActivityCheck") {
                    RecordingActivityCheckView()
                } else {
                    NotesView()
                }
                #else
                NotesView()
                #endif
            }
                .environment(notes)
                .environment(dictionary)
                .environment(dictation)
                .kitAppearance()
                .onOpenURL { url in
                    if ProductIdentity.urlSchemes.contains(url.scheme ?? ""), url.host == "pair" {
                        guard !pairingBusy, dictation.state == .idle else {
                            pairingNotice = "Finish the current dictation before connecting a server."
                            return
                        }
                        if let link = PairingLink(url: url) { pairing = link }
                        else { pairingNotice = "This QR code is not valid. Generate a new one on your server." }
                    } else if ProductIdentity.urlSchemes.contains(url.scheme ?? ""), url.host == "dictate" {
                        let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "host" }?.value
                        #if DEBUG
                        // UI acceptance without recording audio or contacting a server.
                        if ProcessInfo.processInfo.arguments.contains("-keyboardReturnCheck") {
                            dictation.showManualReturn()
                            return
                        }
                        #endif
                        dictation.openedFromKeyboard(host: host)
                    }
                }
                .alert(pairing == nil ? "Operator server" : "Connect this iPhone?", isPresented: Binding(
                    get: { pairing != nil || pairingNotice != nil },
                    set: { if !$0 { pairing = nil; pairingNotice = nil } }
                )) {
                    if let link = pairing {
                        Button("Connect") { connect(link) }
                        Button("Cancel", role: .cancel) { pairing = nil }
                    } else {
                        Button("OK") { pairingNotice = nil }
                    }
                } message: {
                    if let link = pairing {
                        Text("Connect to \(link.platform.absoluteString)? This replaces your current server sign-in.")
                    } else {
                        Text(pairingNotice ?? "")
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { notes.checkpointDraft() }
            if phase == .active {
                ServerCredential.shared.reload()
                Task { await notes.sync() }
                Task { await dictionary.sync() }
            }
        }
    }

    private func connect(_ link: PairingLink) {
        pairing = nil
        pairingBusy = true
        ServerAccount.connectionAttempt = Task { @MainActor in
            defer { pairingBusy = false }
            do {
                let signed = try await ServerAccount.pair(link, deviceName: UIDevice.current.name)
                try Task.checkCancellation()
                let platform = link.platform.absoluteString
                guard let address = signed.speech ?? ServerAccount.speechAddress(for: platform) else { return }
                try ServerCredential.shared.save(signed.token, for: address)
                UserDefaults.standard.set(platform, forKey: ServerAccount.platformKey)
                UserDefaults.standard.set(signed.label, forKey: ServerAccount.accountKey)
                UserDefaults.standard.set(address, forKey: "server.address")
                notes.resetSync()
                dictionary.resetSync()
                await notes.sync()
                await dictionary.sync()
                try Task.checkCancellation()
                pairingNotice = "Connected to \(signed.label)."
            } catch {
                if !Task.isCancelled { pairingNotice = error.localizedDescription }
            }
        }
    }

    /// `Documents/server.json` `{"address", "token"}`, copied in with `devicectl device copy to`
    /// (ios/AGENTS.md), sets the server without typing a 64-character token; it is read once.
    private static func importServerFile() {
        let file = URL.documentsDirectory.appendingPathComponent("server.json")
        guard let data = try? Data(contentsOf: file),
              let values = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        let address = values["address"] ?? UserDefaults.standard.string(forKey: "server.address") ?? ""
        do {
            if let token = values["token"] {
                if token.isEmpty { try ServerCredential.shared.clear() }
                else { try ServerCredential.shared.save(token, for: address) }
            } else if address != UserDefaults.standard.string(forKey: "server.address") {
                try ServerCredential.shared.clear()
            }
        } catch { return } // Keep the import file for a retry.
        if address != UserDefaults.standard.string(forKey: "server.address") || values["token"] != nil {
            // A manual speech credential has no approved web account endpoint.
            UserDefaults.standard.removeObject(forKey: ServerAccount.platformKey)
            UserDefaults.standard.removeObject(forKey: ServerAccount.accountKey)
        }
        if let address = values["address"] { UserDefaults.standard.set(address, forKey: "server.address") }
        try? FileManager.default.removeItem(at: file)
    }
}
