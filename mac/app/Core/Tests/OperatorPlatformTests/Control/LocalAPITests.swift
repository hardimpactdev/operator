import Foundation
import Testing
import OperatorCore
@testable import OperatorPlatform

/// A free port above 1024 that is neither Operator's nor Operator Dev's.
func controlFreePort() async throws -> UInt16 {
    let probe = ControlServer(service: ControlService())
    let port = try await probe.start(port: 0)
    probe.stop()
    try await Task.sleep(for: .milliseconds(50))
    return port
}

@Suite struct LocalAPITests {
    func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "operator-localapi-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    @Test func shutdownClosesTheListenerWithoutTurningOffTheSavedSwitch() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "control.json")
        let api = LocalAPI(configURL: url, prompter: ControlNoPrompt())
        await api.start()
        let port = try await controlFreePort()
        try await api.setPort(port)
        try await api.setEnabled(true)
        await api.stop()
        #expect(!(await api.status()).enabled)
        #expect(ControlConfig.load(from: url).enabled == true)
        #expect(await controlSend(port, "GET", "/status", [("X-Operator-Token", api.service.token)]).status == 0)
    }

    @Test func persist_writes_the_current_settings() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "control.json")
        let api = LocalAPI(configURL: url, prompter: ControlNoPrompt())
        await api.start()
        _ = try api.service.gate.add("*.test")
        try api.service.gate.setAsk(false)
        let saved = ControlConfig.load(from: url)
        #expect(saved.enabled == false)
        #expect(saved.allowedOrigins == ["*.test"])
        #expect(saved.askOrigins == false)
        #expect(saved.token == api.service.token)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode.map { $0 & 0o777 } == 0o600)
    }

    @Test func a_new_install_gets_a_token_and_starts_off() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "control.json")
        let api = LocalAPI(configURL: url, prompter: ControlNoPrompt())
        await api.start()
        #expect(ControlConfig.validToken(api.service.token))
        let status = await api.status()
        #expect(status == LocalAPIStatus(url: "http://127.0.0.1:12321", port: 12321, defaultPort: 12321, enabled: false, error: nil))
        #expect(ControlConfig.load(from: url).token == api.service.token)
        // An install from before tokens keeps its switch and gets one.
        try Data(#"{"enabled":false,"allowedOrigins":["*.test","*"]}"#.utf8).write(to: url)
        let old = LocalAPI(configURL: url, prompter: ControlNoPrompt())
        await old.start()
        #expect(ControlConfig.validToken(old.service.token))
        #expect(old.service.gate.settings().allowed == ["*.test"])
    }

    @Test func the_switch_and_the_port() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "control.json")
        let api = LocalAPI(configURL: url, prompter: ControlNoPrompt())
        await api.start()
        let token = api.service.token
        // The port first, while off: nothing binds.
        let port = try await controlFreePort()
        #expect(try await api.setPort(port).port == port)
        #expect(ControlConfig.load(from: url).port == port)
        await #expect(throws: ControlError("Choose a port from 1024 to 65535.")) { try await api.setPort(80) }
        try await api.setEnabled(true)
        #expect(await api.status().enabled)
        #expect(ControlConfig.load(from: url).enabled == true)
        #expect(await controlSend(port, "GET", "/status", [("X-Operator-Token", token)]).status == 200)
        // Moving a running API binds the new port first and follows it with the Host check.
        let next = try await controlFreePort()
        try await api.setPort(next)
        #expect(await controlSend(next, "GET", "/status", [("X-Operator-Token", token)]).status == 200)
        #expect(await controlSend(port, "GET", "/status", [("X-Operator-Token", token)]).status == 0)
        // A port in use changes nothing.
        let blocker = ControlServer(service: ControlService())
        let taken = try await blocker.start(port: 0)
        await #expect(throws: ControlError("Port \(taken) is in use by another app.")) { try await api.setPort(taken) }
        blocker.stop()
        #expect(api.port == next)
        // Off: the listener closes and the choice is saved.
        try await api.setEnabled(false)
        #expect(await controlSend(next, "GET", "/status", [("X-Operator-Token", token)]).status == 0)
        #expect(ControlConfig.load(from: url).enabled == false)
        // The default port is saved as no port.
        try await api.setPort(0)
        #expect(ControlConfig.load(from: url).port == nil)
    }
}
