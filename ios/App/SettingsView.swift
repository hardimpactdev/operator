import SwiftUI
import DesignKit
import UIKit

struct SettingsView: View {
    @Environment(\.kitTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Environment(NotesStore.self) private var notes
    @AppStorage("server.address") private var address = ""
    private var token: String { ServerCredential.shared.token }
    @AppStorage(ServerAccount.platformKey) private var savedPlatform = ""
    @State private var platform = ""
    @AppStorage(ServerAccount.accountKey) private var account = ""
    @AppStorage(Shared.Key.streamPhrases, store: Shared.defaults) private var streamPhrases = true
    @AppStorage(Shared.Key.layout, store: Shared.defaults) private var layoutMode = "apps"
    @AppStorage(Shared.Key.layoutNotes, store: Shared.defaults) private var layoutNotes = true
    @AppStorage(Shared.Key.spokenPunctuation, store: Shared.defaults) private var spokenPunctuation = true
    @State private var layoutApps: [String] = Shared.defaults.stringArray(forKey: Shared.Key.layoutApps) ?? Shared.defaultLayoutApps
    @AppStorage(OperatorServer.phrasePauseKey) private var phrasePause = 0.25
    @AppStorage(TranscriptionLanguage.key) private var language = TranscriptionLanguage.automatic
    @Environment(DictionaryStore.self) private var dictionary
    private enum SettingsAlert: Identifiable {
        case signOut, removeServer
        case pairing(PairingLink)
        case connection(title: String, message: String)

        var id: String {
            switch self {
            case .signOut: "signOut"
            case .removeServer: "removeServer"
            case .pairing: "pairing"
            case .connection: "connection"
            }
        }
    }
    @State private var settingsAlert: SettingsAlert?
    @State private var scanningQR = false
    @State private var scannedPairing: PairingLink?
    @Environment(Dictation.self) private var dictation
    @State private var checking = false
    @State private var signingIn = false
    @State private var signInError: String?
    @State private var poll: Task<Void, Never>?
    @State private var attemptID = UUID()
    @State private var setupObserver: SignalObserver?
    @State private var keyboardTest = ""
    @FocusState private var testingKeyboard: Bool
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("keyboard.setup.seen") private var keyboardSeen = false
    @AppStorage("keyboard.setup.fullAccess") private var keyboardFullAccess = false
    @AppStorage("keyboard.setup.checkedAt") private var keyboardCheckedAt = 0.0

    private var needsSignIn: Bool { token.isEmpty || notes.requiresSignIn }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    serverSection
                    generalSection
                    keyboardSection
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 28)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(OperatorColor.background)
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack {
                    Text("Settings")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(OperatorColor.text)
                    Spacer()
                    Button("Done", action: close)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(OperatorColor.background)
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .alert(item: $settingsAlert) { alert in
            switch alert {
            case .signOut:
                Alert(title: Text("Sign out of this server?"),
                      message: Text("You’ll need to sign in again to dictate. Your saved notes stay on this iPhone."),
                      primaryButton: .destructive(Text("Sign out"), action: signOut),
                      secondaryButton: .cancel())
            case .removeServer:
                Alert(title: Text("Remove this server?"),
                      message: Text("This signs you out and removes the server address. Your saved notes stay on this iPhone."),
                      primaryButton: .destructive(Text("Remove server"), action: removeServer),
                      secondaryButton: .cancel())
            case let .pairing(link):
                Alert(title: Text("Connect this iPhone?"),
                      message: Text("Connect to \(link.platform.absoluteString)? This replaces your current server sign-in."),
                      primaryButton: .default(Text("Connect")) { pair(link) },
                      secondaryButton: .cancel())
            case let .connection(title, message):
                Alert(title: Text(title), message: Text(message), dismissButton: .default(Text("OK")))
            }
        }
        .sheet(isPresented: $scanningQR, onDismiss: {
            if let link = scannedPairing {
                scannedPairing = nil
                settingsAlert = .pairing(link)
            }
        }) {
            ServerQRScanner { scannedPairing = $0 }
        }
        .onAppear {
            setupObserver = SignalObserver([.keyboardSetupPresent, .keyboardSetupGranted, .keyboardSetupDenied]) { signal in
                keyboardSeen = true
                if signal == .keyboardSetupGranted || signal == .keyboardSetupDenied {
                    keyboardFullAccess = signal == .keyboardSetupGranted
                    keyboardCheckedAt = Date().timeIntervalSince1970
                }
            }
            Signal.keyboardSetupCheck.post()
            platform = displayedPlatform
            Task { await refreshAccount() }
        }
        .onChange(of: displayedPlatform) { previous, current in
            if platform == previous { platform = current }
        }
        .onDisappear { poll?.cancel(); setupObserver = nil }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Signal.keyboardSetupCheck.post() }
        }
        .onChange(of: testingKeyboard) { _, focused in
            if focused { Signal.keyboardSetupCheck.post() }
        }
    }

    private var serverSection: some View {
        SettingsCard(title: "Operator server", footer: "Your server turns speech into text. Saved notes stay on this iPhone when you sign out or remove the server.") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Server address")
                    .font(.body)
                    .foregroundStyle(OperatorColor.text)
                HStack(spacing: 0) {
                    TextField("Server address", text: $platform, prompt: Text("https://product.example.com"))
                        .accessibilityLabel("Server address")
                        .font(.subheadline)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { commitAddress() }
                    Button { scanningQR = true } label: {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.system(size: 19))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Scan server QR code")
                    .accessibilityIdentifier("scanServerQR")
                    .disabled(signingIn || dictation.state != .idle)
                }
                .padding(.leading, 12)
                .padding(.trailing, 2)
                .background(OperatorColor.raised, in: RoundedRectangle(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(OperatorColor.border, lineWidth: 0.5) }
                if needsSignIn {
                    HStack(spacing: 10) {
                        Text("Not connected")
                            .font(.subheadline)
                            .foregroundStyle(OperatorColor.secondary)
                        Spacer()
                        Button(action: startSignIn) {
                            HStack(spacing: 8) {
                                if signingIn { ProgressView().tint(theme.onAccent) }
                                Text(signingIn ? "Signing in…" : "Sign in")
                            }
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                        .disabled(signingIn || platform.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } else {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Signed in").font(.subheadline.weight(.medium))
                            if !account.isEmpty {
                                Text(account).font(.footnote).foregroundStyle(OperatorColor.secondary)
                            }
                        }
                        Spacer()
                        Button("Sign out") { settingsAlert = .signOut }
                            .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                    }
                }
                if let signInError, needsSignIn { statusText(signInError) }
            }
            .padding(14)
            if !address.isEmpty || !platform.isEmpty {
                SettingsDivider()
                HStack(spacing: 12) {
                    Button {
                        guard commitAddress() else { return }
                        Task { await test() }
                    } label: {
                        HStack(spacing: 8) {
                            if checking { ProgressView() }
                            Text("Test connection")
                        }
                    }
                    .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                    .disabled(checking || needsSignIn)
                    Spacer(minLength: 0)
                    if !address.isEmpty || !platform.isEmpty {
                        Button("Remove server") {
                            settingsAlert = .removeServer
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                    }
                }
                .padding(14)
            }
        }
    }

    /// Says what the Stream text switch and the layout do, so neither is mistaken for a bug.
    private var generalFooter: String {
        (streamPhrases
            ? "Paragraphs and lists are added when you stop. Words already typed stay as they are; only the rest is laid out."
            : "Stream text is off: the text appears when you stop, with paragraphs and lists where you asked for them.")
    }

    private var generalSection: some View {
        SettingsCard(title: "General", footer: generalFooter) {
            NavigationLink {
                languageSelection
            } label: {
                SettingsRow(title: "Language", detail: "Used for notes and keyboard dictation") {
                    HStack(spacing: 6) {
                        Text(languageName).font(.subheadline)
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(OperatorColor.secondary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("transcriptionLanguage")
            SettingsDivider()
            SettingsRow(title: "Stream text", detail: streamPhrases ? "Show words while you dictate" : "Off: text appears when you stop") {
                KitSwitch("Stream text", isOn: $streamPhrases)
            }
            if streamPhrases {
                SettingsDivider()
                SettingsRow(title: "Pause before a phrase", detail: "\(Int((phrasePause * 1000).rounded())) ms") {
                    HStack(spacing: 10) {
                        Button {
                            phrasePause = max(0.2, ((phrasePause - 0.05) * 20).rounded() / 20)
                        } label: { Image(systemName: "minus").frame(width: 20, height: 20) }
                        .disabled(phrasePause <= 0.2)
                        .accessibilityLabel("Shorter pause")
                        Button {
                            phrasePause = min(3, ((phrasePause + 0.05) * 20).rounded() / 20)
                        } label: { Image(systemName: "plus").frame(width: 20, height: 20) }
                        .disabled(phrasePause >= 3)
                        .accessibilityLabel("Longer pause")
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                }
            }
            SettingsDivider()
            NavigationLink {
                DictionaryView()
                    .toolbar(.visible, for: .navigationBar)
                    .toolbar { Button("Done", action: close) }
            } label: {
                SettingsRow(title: "Dictionary", detail: "Names and words Operator should know") {
                    HStack(spacing: 8) {
                        Text("\(dictionary.words.count)").font(.subheadline)
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(OperatorColor.secondary)
                }
            }
            .buttonStyle(.plain)
            SettingsDivider()
            SettingsRow(title: "Spoken punctuation", detail: "Turn spoken symbols like dash, slash and colon into characters, e.g. “base colon 5” → base:5") {
                KitSwitch("Spoken punctuation", isOn: $spokenPunctuation)
            }
            SettingsDivider()
            SettingsRow(title: "Paragraphs and lists", detail: "The server lays out what you dictate, by the app you type in") {
                Picker("Paragraphs and lists", selection: $layoutMode) {
                    Text("Off").tag("off")
                    Text("Chosen apps").tag("apps")
                    Text("Everywhere").tag("everywhere")
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("layoutMode")
            }
            SettingsDivider()
            SettingsRow(title: "Notes in Operator", detail: "Lay out notes dictated here") {
                KitSwitch("Notes in Operator", isOn: $layoutNotes)
            }
            if layoutMode == "apps" {
                ForEach(layoutAppChoices, id: \.id) { app in
                    SettingsDivider()
                    SettingsRow(title: app.name, detail: app.id) {
                        KitSwitch(app.name, isOn: Binding(
                            get: { layoutApps.contains(app.id) },
                            set: { on in
                                layoutApps = on ? layoutApps + [app.id] : layoutApps.filter { $0 != app.id }
                                Shared.defaults.set(layoutApps, forKey: Shared.Key.layoutApps)
                            }))
                    }
                }
            }
        }
    }

    private var keyboardSection: some View {
        SettingsCard(title: "Keyboard setup", footer: keyboardSetupFooter) {
            SetupStep(complete: keyboardSeen, title: "Add the Operator keyboard", detail: keyboardSeen ? "Confirmed when the Operator keyboard opened" : "To do · Add Operator in iPhone Settings", url: Self.keyboards, open: open)
            SettingsDivider()
            SetupStep(complete: keyboardFullAccess, title: "Allow Full Access", detail: keyboardFullAccess ? "Confirmed by the Operator keyboard" : "To do · Turn it on for the Operator keyboard", url: Self.operatorKeyboard, open: open)
            SettingsDivider()
            VStack(alignment: .leading, spacing: 10) {
                Text("Check your setup").font(.body).foregroundStyle(OperatorColor.text)
                Text("Tap below and use the globe to switch to Operator. Its keyboard will report whether Full Access is on.")
                    .font(.footnote).foregroundStyle(OperatorColor.secondary)
                TextField("Try the Operator keyboard", text: $keyboardTest)
                    .focused($testingKeyboard)
                    .submitLabel(.done)
                    .onSubmit { testingKeyboard = false }
                    .padding(12)
                    .frame(minHeight: 44)
                    .background(OperatorColor.raised, in: RoundedRectangle(cornerRadius: 14))
                    .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(OperatorColor.border, lineWidth: 0.5) }
                    .accessibilityIdentifier("keyboardSetupTest")
            }
            .padding(14)
        }
    }

    private var keyboardSetupFooter: String {
        if keyboardCheckedAt > 0 {
            let checked = Date(timeIntervalSince1970: keyboardCheckedAt).formatted(date: .abbreviated, time: .shortened)
            return "Last checked \(checked). If you change keyboard settings, use the field above to check again."
        }
        return "iOS lets Operator verify these steps when its keyboard opens here. Until then, they stay to do."
    }

    private var languageName: String {
        TranscriptionLanguage.supported.first { $0.id == language }?.name ?? "Automatic"
    }

    private var languageSelection: some View {
        ScrollView {
            SettingsCard(title: "Transcription language", footer: "Automatic detects the language you speak.") {
                languageOption(TranscriptionLanguage.automatic, name: "Automatic")
                ForEach(TranscriptionLanguage.supported) { option in
                    SettingsDivider()
                    languageOption(option.id, name: option.name)
                }
            }
            .padding(20)
        }
        .background(OperatorColor.background)
        .navigationTitle("Language")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar { Button("Done", action: close) }
    }

    private func languageOption(_ id: String, name: String) -> some View {
        Button {
            language = id
        } label: {
            SettingsRow(title: name) {
                if language == id {
                    Image(systemName: "checkmark").font(.body.weight(.semibold))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(language == id ? .isSelected : [])
    }

    private func statusText(_ message: String) -> some View {
        Text(message)
            .font(.footnote)
            .foregroundStyle(OperatorColor.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func close() {
        guard commitAddress() else { return }
        dismiss()
    }

    /// Settings → General → Keyboard → Keyboards, then the Operator keyboard's own page.
    private static let keyboards = URL(string: "App-prefs:root=General&path=Keyboard/KEYBOARDS")!
    private static let operatorKeyboard = URL(string: "App-prefs:root=General&path=Keyboard/KEYBOARDS/\(ProductIdentity.keyboardBundleID)")!

    private func open(_ url: URL) {
        UIApplication.shared.open(url)
    }

    private var displayedPlatform: String {
        savedPlatform.isEmpty ? ServerAccount.guessPlatform(from: address) : savedPlatform
    }

    /// An unchanged field keeps the speech service advertised by the server, including legacy lists.
    @discardableResult private func commitAddress() -> Bool {
        guard platform != displayedPlatform else { return true }
        if let previous = try? ServerAccount.platformURL(displayedPlatform),
           let next = try? ServerAccount.platformURL(platform), ServerAccount.sameOrigin(previous, next) {
            savedPlatform = platform
            return true
        }
        ServerAccount.connectionAttempt = nil
        signingIn = false
        // The previous bearer belongs to the previous connection.
        guard clearCredential() else { return false }
        account = ""
        savedPlatform = platform
        address = ServerAccount.speechAddress(for: platform) ?? ""
        notes.resetSync()
        dictionary.resetSync()
        return true
    }

    private func accept(_ signed: ServerAccount.SignedIn, platform approved: String) throws {
        let speech = signed.speech ?? ServerAccount.speechAddress(for: approved) ?? ""
        try ServerCredential.shared.save(signed.token, for: speech)
        savedPlatform = approved
        platform = approved
        address = speech
        account = signed.label
    }

    private func startSignIn() {
        poll?.cancel()
        guard commitAddress() else { return }
        signInError = nil
        signingIn = true
        let id = UUID()
        attemptID = id
        let entered = platform
        let name = UIDevice.current.name
        poll = Task {
            defer { if attemptID == id { signingIn = false } }
            do {
                let signed = try await ServerAccount.signIn(platform: entered, deviceName: name)
                try Task.checkCancellation()
                guard entered == platform else { return }
                try accept(signed, platform: entered)
                notes.resetSync()
                dictionary.resetSync()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                signInError = error.localizedDescription
            }
        }
        ServerAccount.connectionAttempt = poll
    }

    private func pair(_ link: PairingLink) {
        guard dictation.state == .idle else { return }
        poll?.cancel()
        signingIn = true
        signInError = nil
        let id = UUID()
        attemptID = id
        poll = Task {
            defer { if attemptID == id { signingIn = false } }
            do {
                let signed = try await ServerAccount.pair(link, deviceName: UIDevice.current.name)
                try Task.checkCancellation()
                try accept(signed, platform: link.platform.absoluteString)
                notes.resetSync()
                dictionary.resetSync()
                await notes.sync()
                await dictionary.sync()
            } catch {
                guard !Task.isCancelled else { return }
                settingsAlert = .connection(title: "Connection failed", message: error.localizedDescription)
            }
        }
        ServerAccount.connectionAttempt = poll
    }

    private func removeServer() {
        guard disconnect() else { return }
        address = ""
        platform = ""
        savedPlatform = ""
        signInError = nil
    }

    private func clearCredential() -> Bool {
        do { try ServerCredential.shared.clear(); return true }
        catch {
            settingsAlert = .connection(title: "Could not remove sign-in", message: error.localizedDescription)
            return false
        }
    }

    private func signOut() { _ = disconnect() }

    private func disconnect() -> Bool {
        ServerAccount.connectionAttempt = nil
        signingIn = false
        let platform = savedPlatform
        let token = token
        guard clearCredential() else { return false }
        account = ""
        notes.resetSync()
        dictionary.resetSync()
        Task { await ServerAccount.signOut(platform: platform, token: token) }
        return true
    }

    private func refreshAccount() async {
        let platform = savedPlatform
        guard !token.isEmpty, !platform.isEmpty else { return }
        do {
            let bearer = token
            let label = try await ServerAccount.who(platform: platform, token: bearer)
            if savedPlatform == platform, token == bearer { account = label }
        } catch {
            // A client token (made with --create-client) is not a device sign-in, so /devices/me
            // rejects it. Keep it: dictation still uses it. Sign out is the way to drop it.
        }
    }

    private struct SetupStep: View {
        var complete: Bool
        var title: String
        var detail: String
        var url: URL?
        var open: (URL) -> Void

        var body: some View {
            Button { if let url { open(url) } } label: {
                HStack(spacing: 12) {
                    Image(systemName: complete ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(complete ? Color.green : OperatorColor.tertiary)
                        .frame(width: 28, height: 28)
                    SettingsRow(title: title, detail: detail) {
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(OperatorColor.secondary)
                    }
                    .padding(.leading, -14)
                }
                .padding(.leading, 14)
            }
            .buttonStyle(.plain)
        }
    }

    private func test() async {
        checking = true
        defer { checking = false }
        guard let server = OperatorServer.current else {
            settingsAlert = .connection(title: "Connection failed", message: "Add a server address and sign in.")
            return
        }
        do {
            let page = try await server.notes(since: nil)
            settingsAlert = .connection(title: "Connection verified", message: "Connected. \(page.notes.count) notes on the server.")
        } catch {
            settingsAlert = .connection(title: "Connection failed", message: error.localizedDescription)
        }
    }
}

/// The Mac settings primitives, sized for touch and using the same color tokens.
private struct SettingsCard<Content: View>: View {
    let title: String
    var footer: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(OperatorColor.text)
                .padding(.horizontal, 12)
            VStack(spacing: 0) { content }
                .background(OperatorColor.surface, in: RoundedRectangle(cornerRadius: 24))
                .clipShape(RoundedRectangle(cornerRadius: 24))
                .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(OperatorColor.separator, lineWidth: 0.5) }
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(OperatorColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .lineSpacing(2)
            }
        }
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body).foregroundStyle(OperatorColor.text)
                if let detail {
                    Text(detail).font(.footnote).foregroundStyle(OperatorColor.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}

/// A keyboard host the layout pass may cover: the apps with known return schemes plus the ones
/// already chosen.
private struct LayoutAppChoice: Identifiable, Hashable {
    let id: String
    let name: String
}

extension SettingsView {
    fileprivate var layoutAppChoices: [LayoutAppChoice] {
        let names = ["com.apple.mobilemail": "Mail", "net.whatsapp.WhatsApp": "WhatsApp", "com.apple.MobileSMS": "Messages",
                     "com.apple.mobilenotes": "Notes", "com.apple.Pages": "Pages", "com.apple.reminders": "Reminders",
                     "net.shinyfrog.bear-iOS": "Bear", "com.tinyspeck.chatlyio": "Slack", "ph.telegra.Telegraph": "Telegram"]
        var ids = Array(names.keys)
        for id in layoutApps where !ids.contains(id) { ids.append(id) }
        return ids.sorted { (names[$0] ?? $0).localizedCaseInsensitiveCompare(names[$1] ?? $1) == .orderedAscending }
            .map { LayoutAppChoice(id: $0, name: names[$0] ?? $0) }
    }
}

private struct SettingsDivider: View {
    var body: some View { Rectangle().fill(OperatorColor.separator).frame(height: 0.5) }
}
