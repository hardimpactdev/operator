import Foundation
import OperatorCore
import Synchronization

/// Settings → Local API's state (Tauri `control_status`).
public struct LocalAPIStatus: Sendable, Equatable, Codable {
    public var url: String
    public var port: UInt16
    public var defaultPort: UInt16
    public var enabled: Bool
    public var error: String?

    public init(url: String, port: UInt16, defaultPort: UInt16, enabled: Bool, error: String? = nil) {
        self.url = url; self.port = port; self.defaultPort = defaultPort; self.enabled = enabled; self.error = error
    }
}

/// The Local API's lifecycle: control.json, the token, the switch and the port (port of
/// `control::start`, `set_control_enabled`, `set_control_port` and `persist`). The website list
/// is `service.gate` (`WebsiteSettings`); its changes are saved here.
public actor LocalAPI {
    public nonisolated let service: ControlService
    public nonisolated let configURL: URL
    private nonisolated let prompter: any ApprovalPrompting
    /// The saved `enabled` value and the chosen port (0: the default), read by the gate's saver.
    private nonisolated let saved = Mutex<(enabled: Bool, port: UInt16)>((false, 0))
    /// One control.json writer at a time.
    private nonisolated let writing = Mutex(())
    private var server: ControlServer?
    private var error: String?

    public init(configURL: URL = ControlConfig.defaultURL, service: ControlService = ControlService(), prompter: any ApprovalPrompting = NoApprovalPrompt()) {
        self.configURL = configURL
        self.service = service
        self.prompter = prompter
    }

    public nonisolated var port: UInt16 {
        let port = saved.withLock { $0.port }
        return port == 0 ? ControlConfig.defaultPort : port
    }

    public func status() -> LocalAPIStatus {
        LocalAPIStatus(url: "http://127.0.0.1:\(port)", port: port, defaultPort: ControlConfig.defaultPort, enabled: server != nil, error: error)
    }

    /// Loads control.json, gives the install a token (also installs from before tokens) and
    /// starts the API when it was on. New installations start with it off.
    public func start() async {
        let config = ControlConfig.load(from: configURL)
        let enabled = config.enabled ?? false
        saved.withLock { $0 = (enabled, config.port ?? 0) }
        service.port = port
        service.gate.load(allowed: config.allowedOrigins, ask: config.askOrigins)
        service.gate.configure(prompter: prompter, saver: { [self] () throws(ControlError) in try persist() })
        if let token = config.token {
            service.token = token
        } else {
            service.token = ControlConfig.newToken()
            do { try persist() } catch {
                // Without a token every request is refused; say why in Settings.
                service.token = ""
                self.error = "Could not create the Local API token: \(error.message)"
                return
            }
        }
        if enabled {
            do { try await setEnabled(true) } catch { self.error = error.message }
        }
    }

    /// Process shutdown: stop listening and cancel requests without changing the saved switch.
    public func stop() {
        service.cancelPending()
        server?.stop()
        server = nil
    }

    public func setEnabled(_ enabled: Bool) async throws(ControlError) {
        var bound: ControlServer?
        if enabled && server == nil {
            let candidate = ControlServer(service: service)
            try await candidate.start(port: port)
            bound = candidate
        }
        guard ControlConfig.validToken(service.token) else {
            bound?.stop()
            throw ControlError("The Local API has no token; restart Operator.")
        }
        let was = saved.withLock { state in defer { state.enabled = enabled }; return state.enabled }
        do { try persist() } catch {
            saved.withLock { $0.enabled = was }
            bound?.stop()
            throw error
        }
        if !enabled {
            // An open website prompt closes; its requests get 403. Waiting requests get 503.
            service.cancelPending()
            server?.stop()
            server = nil
        } else if let bound {
            server = bound
        }
        error = nil
    }

    /// Settings → Local API → Port. A running API moves at once: the new port is bound first,
    /// so a port in use changes nothing. 0 restores the default.
    @discardableResult
    public func setPort(_ requested: UInt16) async throws(ControlError) -> LocalAPIStatus {
        let port = requested == 0 ? ControlConfig.defaultPort : requested
        guard ControlConfig.validPort(port) else { throw ControlError(LocalAPISettings.portRangeMessage) }
        if port != self.port {
            var bound: ControlServer?
            if server != nil {
                let candidate = ControlServer(service: service)
                try await candidate.start(port: port)
                bound = candidate
            }
            let was = saved.withLock { state in defer { state.port = port == ControlConfig.defaultPort ? 0 : port }; return state.port }
            do { try persist() } catch {
                saved.withLock { $0.port = was }
                bound?.stop()
                throw error
            }
            service.port = port
            if let bound {
                // Requests on the old port finish there; new ones use the new port.
                server?.stop()
                server = bound
            }
        }
        return status()
    }

    /// Writes control.json with the current settings.
    nonisolated func persist() throws(ControlError) {
        try writing.withLock { _ throws(ControlError) in
            let (enabled, port) = saved.withLock { ($0.enabled, $0.port) }
            let (allowed, ask) = service.gate.settings()
            let config = ControlConfig(enabled: enabled, port: port == 0 ? nil : port, token: service.token, allowedOrigins: allowed, askOrigins: ask)
            try config.save(to: configURL)
        }
    }
}
