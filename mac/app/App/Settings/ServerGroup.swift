import SwiftUI
import DesignKit
import OperatorCore
import OperatorPlatform

struct ServerGroup: View {
    @Bindable var model: AppModel
    @State private var showingTest = false
    @State private var confirmingSignOut = false

    @State private var setup = OpenAISetup()
    @State private var removing = false

    private var client: OpenAIClient? { model.coordinator.openAIClient }

    private func selectOpenAI() {
        var settings = model.settings.server
        settings.provider = .openAI
        settings.enabled = true
        model.settings.server = settings
        model.coordinator.openAINotice = nil
    }

    private func choose(_ provider: RemoteProvider) {
        setup.cancelTest()
        if provider == .openAI {
            guard let client else { return }
            Task { await setup.check(client, select: selectOpenAI) }
        } else {
            model.settings.server.provider = provider
        }
    }

    var body: some View {
        let server = model.settings.server
        let account = model.server
        let c = model.coordinator
        let detail = server.usesOpenAI ? RemoteProvider.openAI.name : AppTexts.serverStatus(c.settings.server, c.serverStatus)
        KitGroup("Remote transcription", footer: server.enabled ? "If remote transcription fails, Operator uses this Mac when local recognition is ready." : nil) {
            KitRow("Use remote transcription", detail: server.enabled ? detail : "Dictation runs on this Mac.") {
                KitSwitch("Use remote transcription", isOn: Binding(get: { server.enabled }, set: { enabled in
                    if enabled && server.provider == .openAI { choose(.openAI) }
                    else { model.settings.server.enabled = enabled }
                }))
                .disabled(setup.busy)
            }
            if server.enabled {
                KitRow("Provider") {
                    KitPicker(selection: Binding(get: { server.provider }, set: choose),
                              options: RemoteProvider.allCases.map { ($0, $0.name) })
                        .disabled(setup.busy)
                        .accessibilityLabel("Remote transcription provider")
                }
            }
            if let problem = setup.problem, !setup.editing {
                KitRow("OpenAI API key", detail: problem) {
                    Button("Retry") { choose(.openAI) }.buttonStyle(.kit)
                }
            }
            if server.usesOpenAI {
                KitRow("Transcription mode", detail: server.openAIMode == .standard
                       ? "Standard transcribes each phrase when you pause or stop."
                       : "Live transcribes while you speak.") {
                    KitPicker(selection: $model.settings.server.openAIMode,
                              options: OpenAITranscriptionMode.allCases.map { ($0, $0.name) })
                        .accessibilityLabel("Transcription mode")
                }
                KitRow("OpenAI API account", detail: OpenAIKeyView.notice) {
                    Link("OpenAI API keys", destination: OpenAIKeyView.keysURL)
                }
                KitRow("API key", detail: setup.busy ? "Checking Keychain…" : setup.saved ? "Key saved" : "Add a key to dictate with OpenAI.") {
                    HStack(spacing: Kit.Space.s) {
                        Button(setup.saved ? "Replace key" : "Add key") { setup.editing = true }.buttonStyle(.kit)
                        if setup.saved {
                            Button("Remove key", role: .destructive) { removing = true }.buttonStyle(.kit)
                        }
                    }.disabled(setup.busy)
                }
                KitRow("Test connection", detail: "Checks session setup without sending audio or Dictionary terms.") {
                    Button("Test") { if let client { setup.test(client, mode: server.openAIMode) } }
                        .buttonStyle(.kit).disabled(setup.busy || !setup.saved)
                        .accessibilityLabel("Test OpenAI connection")
                }
            }
            if server.usesOperator {
                KitRow("Address", detail: "The Operator server's address. Sign in shows a code to approve in your browser.") {
                    HStack(spacing: Kit.Space.s) {
                        KitTextField("https://operator.example.com", text: Bindable(account).platformDraft)
                            .frame(width: 200)
                            .onSubmit { account.startSignIn() }
                            .disabled(server.account != nil || account.signIn != nil || account.signingOut)
                            .accessibilityLabel("Operator server address")
                        Button("Sign in") { account.startSignIn() }
                            .buttonStyle(.kit)
                            .disabled(server.account != nil || account.signIn != nil || account.signingOut || account.platformDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if let signedIn = server.account {
                    KitRow(signedIn.user.isEmpty ? "Signed in" : "Signed in as \(signedIn.user)",
                           detail: [signedIn.team, signedIn.device].filter { !$0.isEmpty }.joined(separator: " · ")) {
                        Button("Sign out", role: .destructive) { confirmingSignOut = true }
                            .buttonStyle(.kit)
                            .disabled(account.signingOut)
                            .accessibilityLabel("Sign out of the Operator platform")
                    }
                }
                KitRow("Test connection", detail: "Checks the address, this Mac's token and the GPU, and where dictation runs now.") {
                    Button("Test") {
                        c.settings = model.dictationSettings
                        c.testServer()
                        showingTest = true
                    }
                    .buttonStyle(.kit)
                    .disabled(!model.dictationSettings.server.isReady)
                    .accessibilityLabel("Test the Operator server connection")
                }
            }
        }
        .confirmationDialog("Sign out of the Operator platform?", isPresented: $confirmingSignOut) {
            Button("Sign Out", role: .destructive) { account.signOut() }
        } message: {
            Text("This Mac stops using the server until you sign in again. Dictation runs on this Mac meanwhile.")
        }
        .sheet(isPresented: $showingTest, onDismiss: { c.cancelServerTest() }) {
            ServerTestView(model: model, done: { c.cancelServerTest(); showingTest = false })
        }
        .confirmationDialog("Remove the OpenAI API key?", isPresented: $removing) {
            Button("Remove key", role: .destructive) {
                guard let client else { return }
                Task {
                    await setup.remove(client) {
                        var settings = model.settings.server
                        settings.enabled = false
                        settings.provider = .selfHosted
                        model.settings.server = settings
                        c.openAINotice = nil
                    }
                }
            }
        } message: { Text("Dictation will return to this Mac.") }
        .sheet(isPresented: Bindable(setup).editing, onDismiss: { setup.cancelTest() }) {
            OpenAIKeyView(model: model, setup: setup, select: selectOpenAI)
        }
        .sheet(isPresented: Binding(get: { setup.testing && !setup.editing }, set: { if !$0 { setup.cancelTest() } })) {
            ServerTestView(model: model, done: setup.cancelTest, openAI: setup, retry: { if let client { setup.test(client, mode: server.openAIMode) } })
        }
        .task(id: server.usesOpenAI ? (c.openAINotice ?? "enabled") : "off") {
            if server.usesOpenAI, let client { await setup.check(client) }
        }
        .onChange(of: server.openAIMode) { setup.cancelTest(); model.coordinator.openAINotice = nil }
        .onChange(of: server.provider) { setup.cancelTest() }
        .onChange(of: server.enabled) { setup.cancelTest() }
        .onAppear { account.preparePlatformDraft(server) }
        .onDisappear { setup.cancelTest(); c.cancelServerTest(); showingTest = false }
    }
}
