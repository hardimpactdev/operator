import AppKit
import Foundation
import Observation
import OperatorCore
import OperatorPlatform

/// This Mac's account on the Operator platform (port of App.tsx 1512–1583 and `server_account.rs`):
/// the Keychain's device token for the coordinator, the device-code sign-in in its pop-up window,
/// sign-out, Dictionary sync and the upload of final dictations to the platform's history.
@MainActor @Observable
final class ServerAccountModel: DictationTranscriptUploading {
    /// A sign-in in its pop-up: the platform, then its code, or why it failed.
    struct SignIn: Equatable {
        var platform: String
        var code: SignInCode?
        var error: String?
        /// The platform's host and port, for the pop-up's second line.
        var host: String {
            guard let url = try? ServerAddresses.platform(platform), let host = url.host() else { return platform }
            return url.port.map { "\(host):\($0)" } ?? host
        }
    }

    /// The Keychain's device token while signed in; nil before it is read, or when there is none.
    var deviceToken: String?
    /// The running sign-in; nil while the pop-up is closed.
    var signIn: SignIn?
    /// Settings → Operator server → Address, until a sign-in uses it.
    var platformDraft = ""
    var signingOut = false
    var lastSynced: Date?
    var syncError: String?
    @ObservationIgnored private var credentialGeneration = 0
    @ObservationIgnored private var syncSchedule = DictionarySyncSchedule()
    @ObservationIgnored private var connected = false

    @ObservationIgnored private var client: ServerAccountClient?
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var signInTask: Task<Void, Never>?
    @ObservationIgnored lazy var signInWindow = SignInWindowController(account: self)
    @ObservationIgnored private var syncing = false
    @ObservationIgnored private var syncAgain = false
    @ObservationIgnored private var syncDelay: (any DictationTimer)?
    @ObservationIgnored private let clock: any DictationClock
    @ObservationIgnored private var syncInputs: SyncInputs?

    init(clock: any DictationClock = SystemDictationClock()) { self.clock = clock }

    /// Starts the account's work: reads the token when this Mac is signed in, and syncs the
    /// Dictionary whenever it or the server changes.
    func attach(_ model: AppModel, client: ServerAccountClient) {
        self.model = model
        self.client = client
        restoreAccount()
        watchDictionary()
        watchConnection()
        scheduleSync()
    }

    private func restoreAccount() {
        guard let model, let client, model.settings.server.usesOperator,
              model.settings.server.account != nil, deviceToken == nil else { return }
        let tokens = client.tokens
        let generation = credentialGeneration
        Task {
            let token = await Task.detached { tokens.read() }.value
            guard generation == self.credentialGeneration, model.settings.server.usesOperator,
                  model.settings.server.account != nil else { return }
            self.tokenChanged(token)
        }
    }

    /// The platform field's starting value: the saved platform, else guessed from the engine's address.
    func preparePlatformDraft(_ server: ServerSettings) {
        guard platformDraft.isEmpty else { return }
        platformDraft = server.platform.isEmpty ? ServerAddresses.guessPlatform(server.address) : server.platform
    }

    private func tokenChanged(_ token: String?) {
        deviceToken = token
        guard let model else { return }
        model.coordinator.settings = model.dictationSettings
    }

    // MARK: Sign in

    /// Opens the pop-up and asks the platform for a code; then polls until the user approved it.
    func startSignIn() {
        guard model?.settings.server.usesOperator == true, let client, !signingOut, model?.settings.server.account == nil else { return }
        let platform = platformDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !platform.isEmpty else { return }
        run += 1
        let current = run
        signIn = SignIn(platform: platform)
        signInWindow.show()
        signInTask?.cancel()
        signInTask = Task { await self.runSignIn(platform: platform, run: current, client: client) }
    }

    private func runSignIn(platform: String, run current: Int, client: ServerAccountClient) async {
        do {
            let code = try await client.start(platform: platform)
            guard run == current, model?.settings.server.usesOperator == true else { return }
            signIn?.code = code
            let until = Date().addingTimeInterval(code.expiresIn)
            while run == current, Date() < until {
                try? await Task.sleep(for: .seconds(code.interval))
                guard run == current, model?.settings.server.usesOperator == true else { return }
                let poll = try await client.poll(platform: platform, deviceCode: code.deviceCode)
                guard run == current, model?.settings.server.usesOperator == true else { return }
                switch poll {
                case .pending: continue
                case .approved(let signedIn): finishSignIn(signedIn, platform: platform)
                case .denied: failSignIn("The sign-in was denied.")
                case .expired: failSignIn("The code expired. Sign in again.")
                }
                return
            }
            if run == current { failSignIn("The code expired. Sign in again.") }
        } catch {
            if run == current { failSignIn(error.message) }
        }
    }

    private func finishSignIn(_ signedIn: SignedIn, platform: String) {
        signIn = nil
        signInWindow.close()
        credentialGeneration += 1
        deviceToken = signedIn.token
        guard let model else { return }
        var server = model.settings.server
        server.enabled = true
        server.platform = platform
        server.account = signedIn.account
        // A hand-entered client token is replaced by the device's.
        server.token = ""
        server.address = signedIn.address
        model.settings.server = server
        model.coordinator.settings = model.dictationSettings
    }

    private func failSignIn(_ message: String) {
        signIn?.error = message
    }

    /// The pop-up's Try again: a new code from the same platform.
    func retrySignIn() {
        guard let platform = signIn?.platform else { return }
        platformDraft = platform
        startSignIn()
    }

    /// The pop-up's Cancel, Escape or close button.
    func cancelSignIn() {
        run += 1
        signInTask?.cancel()
        signIn = nil
        signInWindow.close()
    }

    /// The pop-up's Open browser: the platform's approval page with the code filled in.
    func openBrowser() {
        if let page = signIn?.code?.page { NSWorkspace.shared.open(page) }
    }

    // MARK: Sign out

    /// The platform drops the device (best effort), the Keychain forgets the token.
    func signOut() {
        guard let model, !signingOut, model.settings.server.usesOperator, model.settings.server.account != nil else { return }
        // This method is called only by the confirmed Sign out action. Clear local state now,
        // never in a delayed network completion that could erase a newer sign-in.
        signingOut = true
        credentialGeneration += 1
        cancelSignIn()
        let platform = model.settings.server.platform
        let client = self.client
        deviceToken = nil
        model.settings.server.token = ""
        model.settings.server.account = nil
        model.coordinator.settings = model.dictationSettings
        syncDelay?.cancel()
        syncError = nil
        lastSynced = nil
        Task {
            await client?.signOut(platform: platform)
            self.signingOut = false
        }
    }

    @ObservationIgnored private var uploads: [UUID: Task<Void, Never>] = [:]

    func destinationChanged() {
        credentialGeneration += 1
        restoreAccount()
        for task in uploads.values { task.cancel() }
        syncDelay?.cancel()
        syncTask?.cancel()
        if signIn != nil { cancelSignIn() }
    }

    // MARK: Transcript upload

    /// A final dictation goes to the platform's history (the coordinator checks that this Mac is
    /// signed in). The local history is saved first; a failed upload is not retried.
    func upload(_ run: DictationRunRecord, platform: String) {
        guard let model, let client, let deviceToken, !deviceToken.isEmpty else { return }
        let destination = model.settings.server
        guard destination.usesOperator, destination.account != nil, platform == destination.platform else { return }
        let transcript = TranscriptUpload(run)
        let id = UUID()
        uploads[id] = Task {
            defer { uploads[id] = nil }
            guard !Task.isCancelled, model.settings.server == destination, self.deviceToken == deviceToken else { return }
            do throws(ServerAccountError) {
                try await client.upload(platform: platform, transcript, authorizedToken: deviceToken)
            } catch {
                FileHandle.standardError.write(Data("Operator: the transcript could not be saved on the Operator platform: \(error.message)\n".utf8))
            }
        }
    }

    // MARK: Dictionary sync

    /// What a sync depends on (App.tsx: the words, their apps, the token and the address).
    private struct SyncInputs: Equatable {
        var words: String
        var apps: DictionaryApps
        var token: String
        var address: String
        var enabled: Bool
    }

    /// The token the server knows this Mac by: the device's when signed in, else a hand-entered one.
    private var token: String {
        guard let server = model?.settings.server else { return "" }
        return server.account == nil ? server.token : deviceToken ?? ""
    }

    private var currentInputs: SyncInputs? {
        guard let model else { return nil }
        return SyncInputs(words: model.dictionary.state.words, apps: model.dictionary.state.apps, token: token,
                          address: model.settings.server.address, enabled: model.settings.server.usesOperator)
    }

    /// Syncs 0.4 s after the words, their apps, the token or the address changed. Changes to the
    /// sync state alone (written by the sync itself) do not count.
    private func watchDictionary() {
        let inputs = withObservationTracking { currentInputs } onChange: { [weak self] in
            Task { @MainActor in self?.watchDictionary() }
        }
        if inputs != syncInputs {
            let first = syncInputs == nil
            syncInputs = inputs
            if !first { scheduleSync() }
        }
    }

    private func watchConnection() {
        let ready = withObservationTracking {
            model?.coordinator.serverStatus?.state == "ready"
        } onChange: { [weak self] in
            Task { @MainActor in self?.watchConnection() }
        }
        let reconnected = ready && !connected
        connected = ready
        if reconnected { scheduleSync(after: 0) }
        else if !ready, syncSchedule.failures == 0 { syncDelay?.cancel() }
    }

    @ObservationIgnored private var syncTask: Task<Void, Never>?

    private func scheduleSync(after delay: Double = 0.4) {
        syncDelay?.cancel()
        syncDelay = clock.schedule(after: delay) { [weak self] in
            guard let self else { return }
            if self.syncing { self.syncAgain = true; return }
            self.syncTask = Task { await self.sync() }
        }
    }

    private func sync() async {
        guard let model, let client else { return }
        if syncing { syncAgain = true; return }
        guard model.settings.server.usesOperator else { syncError = nil; return }
        let token = self.token.trimmingCharacters(in: .whitespaces)
        let address = model.settings.server.address
        guard !token.isEmpty, !address.isEmpty else {
            syncError = model.settings.server.account == nil ? "Sign in to sync the Dictionary." : "Waiting for this Mac's saved sign-in."
            return
        }
        let generation = credentialGeneration
        syncing = true
        var next: Double?
        do throws(ServerAccountError) {
            let outcome = try await DictionarySyncPass.run(model.dictionary) { call throws(ServerAccountError) in
                guard !Task.isCancelled, generation == self.credentialGeneration, model.settings.server.usesOperator,
                      address == model.settings.server.address, token == self.token.trimmingCharacters(in: .whitespaces) else {
                    throw ServerAccountError("The server connection changed. Sync will try again.")
                }
                let response = try await client.dictionary(address: address, token: token, call)
                guard !Task.isCancelled, generation == self.credentialGeneration, model.settings.server.usesOperator,
                      address == model.settings.server.address, token == self.token.trimmingCharacters(in: .whitespaces) else {
                    throw ServerAccountError("The server connection changed. Sync will try again.")
                }
                return response
            }
            if outcome == .again { syncAgain = true }
            else { lastSynced = clock.now; syncError = nil }
            next = syncSchedule.succeeded(connected: connected)
        } catch {
            // A network error or an unauthenticated response is not proof of revocation.
            // Keep the account and Keychain token, and retry without changing the sync protocol.
            if !Task.isCancelled, generation == credentialGeneration {
                syncError = error.message + " Retrying…"
                next = syncSchedule.failed()
            }
        }
        syncing = false
        guard model.settings.server.usesOperator else { return }
        if syncAgain { syncAgain = false; scheduleSync(after: 0.4) }
        else if let next { scheduleSync(after: next) }
    }
}
