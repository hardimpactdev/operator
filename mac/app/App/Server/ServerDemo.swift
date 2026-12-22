#if DEBUG
import AppKit
import Foundation
import OperatorCore

/// Debug builds only: the Operator server account for the demo (App/MacDemo.swift). Nothing reads
/// the Keychain or reaches a platform.
///
///   OPERATOR_UI_ACCOUNT=signed-in        signed in as the maintainer, with the device token
///   OPERATOR_UI_ACCOUNT=signing-in       the sign-in pop-up with a code, waiting for approval
///   OPERATOR_UI_ACCOUNT=signing-in-error the pop-up after the platform refused
@MainActor
enum ServerDemo {
    private static let environment = ProcessInfo.processInfo.environment

    static func configure(_ model: AppModel) {
        defer {
            configureTest(model)
            if let sync = environment["OPERATOR_UI_DICTIONARY_SYNC"] {
                if sync == "error" { model.server.syncError = "Cannot reach the Operator server. Retrying…" }
                else { model.server.lastSynced = Date().addingTimeInterval(-120) }
            }
        }
        guard environment["OPERATOR_UI_SERVER"] == "1" || environment["OPERATOR_UI_ACCOUNT"] != nil else { return }
        let state = environment["OPERATOR_UI_ACCOUNT"] ?? "signed-out"
        let account = model.server
        account.platformDraft = "http://192.0.2.7:12332"
        switch state {
        case "signed-out":
            model.settings.server.token = ""
            model.settings.server.account = nil
            model.coordinator.settings = model.dictationSettings
            model.coordinator.handle(HelperEvent("serverStatus", engine: .speech, ["state": "off"]))
        case "signed-in":
            account.deviceToken = "demo"
            var server = model.settings.server
            server.enabled = true
            server.address = "192.0.2.7:12330"
            server.platform = "http://192.0.2.7:12332"
            server.token = ""
            server.account = ServerAccount(user: "Nick", team: "Rivera", device: "Nick's MacBook Pro")
            model.settings.server = server
            model.coordinator.settings = model.dictationSettings
            model.coordinator.handle(HelperEvent("serverStatus", engine: .speech, ["state": "ready", "name": "gpuhost", "latency": 9.4]))
        case "signing-in", "signing-in-error":
            var signIn = ServerAccountModel.SignIn(platform: "http://192.0.2.7:12332")
            if state == "signing-in" {
                signIn.code = SignInCode(deviceCode: "demo", userCode: "WDJB-MJHT", page: URL(string: "http://192.0.2.7:12332/device?code=WDJB-MJHT")!)
            } else {
                signIn.error = "The platform does not answer at http://192.0.2.7:12332/. Check the address and the network, then try again."
            }
            account.signIn = signIn
            // After the main window has come forward, so the pop-up is in front of it.
            Task {
                try? await Task.sleep(for: .seconds(0.6))
                account.signInWindow.show()
            }
        default: break
        }
    }
    private static func configureTest(_ model: AppModel) {
        guard let state = environment["OPERATOR_UI_SERVER_TEST"] else { return }
        let c = model.coordinator
        c.settings = model.dictationSettings
        c.testServer()
        guard let id = c.serverTest?.requestId else { return }
        var fields: [String: HelperJSON] = [
            "requestId": .string(id), "phase": "gpu",
            "address": ["ok": true, "server": "gpuhost", "version": "0.1.0", "roundTrip": 49],
            "token": ["ok": true, "user": "Nick"],
        ]
        if state != "running" {
            fields["done"] = true
            fields["gpu"] = state == "failed" ? ["error": "No answer in 3 s (busy, or the GPU does not answer)"]
                : ["ok": true, "total": 261, "gpu": 41]
        }
        c.handle(HelperEvent("serverTest", engine: .speech, fields))
    }

}
#endif
