import Foundation
import Synchronization

/// What a dictation route asks for (Tauri's `dictation-control` event `action`).
public enum DictationAction: String, Sendable, Equatable, CaseIterable {
    /// `POST /dictate`
    case toggle
    /// `POST /dictate/start`
    case start
    /// `POST /dictate/stop`
    case stop
    /// `POST /dictate-stop`: stop (or join the transcription), force paste, wait for the paste.
    case stopAndWait
    /// `POST /dictate/cancel`
    case cancel
    /// `POST /dictate/wait`: a caller session's transcript once it is final, without stopping it.
    case wait
}

/// One request on a dictation route, handed to the coordinator.
public struct DictationRequest: Sendable, Equatable {
    public var id: String
    public var action: DictationAction
    /// The body's optional `paste` (only `start`/`toggle` use it).
    public var paste: Bool?
    /// The body's caller session (optional on `start`, `stop`, `cancel`; required on `wait`):
    /// never pasted, answered by ID.
    public var session: String?
    /// The acknowledgement deadline: 3 s after the server received the request. A request
    /// handled after it gets `ControlReply.expired` (React compared `Date.now()` with `expires`).
    public var expires: ContinuousClock.Instant
    public init(id: String, action: DictationAction, paste: Bool?, session: String? = nil, expires: ContinuousClock.Instant) {
        self.id = id; self.action = action; self.paste = paste; self.session = session; self.expires = expires
    }
    public var isExpired: Bool { ContinuousClock.now >= expires }
    /// `/dictate-stop`, a session's stop and `/dictate/wait` answer once the transcript is final.
    public var waits: Bool { Self.waits(action, session: session) }
    public static func waits(_ action: DictationAction, session: String?) -> Bool {
        action == .stopAndWait || action == .wait || (action == .stop && session != nil)
    }
}

/// The coordinator's answer: the HTTP status and the JSON body, which carries `code` too, as
/// React's `control_reply` results did.
public struct ControlReply: Sendable, Equatable {
    public var code: Int
    public var body: ControlJSON

    public init(code: Int, _ fields: [String: ControlJSON]) {
        var fields = fields
        fields["code"] = .int(Int64(code))
        self.code = code
        self.body = .object(fields)
    }

    // remoteControl (src/App.tsx)
    public static func unchanged(_ status: StatusSnapshot.Status) -> ControlReply { ControlReply(code: 200, ["action": "unchanged", "status": .string(status.rawValue)]) }
    /// `action`: "start", "stop" or "cancel"; `status` after the change began.
    public static func accepted(_ action: String, _ status: StatusSnapshot.Status) -> ControlReply { ControlReply(code: 202, ["action": .string(action), "status": .string(status.rawValue)]) }
    public static func busy(_ status: StatusSnapshot.Status) -> ControlReply { ControlReply(code: 409, ["error": .string("\(ProductIdentity.localAPIProductName) is busy"), "status": .string(status.rawValue)]) }
    public static let expired = ControlReply(code: 503, ["error": .string("Request expired before \(ProductIdentity.localAPIProductName) could handle it")])

    // stopAndWait (`/dictate-stop`) and its completion (`finishWaiters`)
    public static let commandExecuting = ControlReply(code: 409, ["error": "A voice command is executing; no dictation paste is pending", "pasted": false])
    public static let noActiveDictation = ControlReply(code: 409, ["error": "No dictation is active", "pasted": false])
    public static let completionTimedOut = ControlReply(code: 504, ["error": "Timed out waiting for transcription and paste", "pasted": false])
    public static let pasted = ControlReply(code: 200, ["status": "complete", "transcribed": true, "pasted": true])
    public static func pasteSkipped(_ message: String?) -> ControlReply { ControlReply(code: 409, ["error": .string(message ?? "Paste skipped"), "transcribed": true, "pasted": false]) }
    /// "Dictation cancelled", or "Dictation cancelled; the transcript goes to the history" (Escape after 20 s), or a command's message.
    public static func cancelled(_ message: String = "Dictation cancelled") -> ControlReply { ControlReply(code: 409, ["error": .string(message), "pasted": false]) }
    public static let noSpeech = ControlReply(code: 422, ["error": "No speech detected", "pasted": false])
    public static let pasteNotRequested = ControlReply(code: 422, ["error": "Paste was not requested", "pasted": false])
    /// "Speech worker stopped", "Could not send paste", "Dictation failed", …
    public static func failed(_ message: String) -> ControlReply { ControlReply(code: 500, ["error": .string(message), "pasted": false]) }
}

/// The Local API's deadlines.
public enum ControlTimeouts {
    /// Normal dictation routes: the coordinator acknowledges within this, else 503.
    public static let acknowledgement: Duration = .seconds(3)
    /// `/dictate-stop`: the coordinator answers 504 `completionTimedOut` after this…
    public static let completion: Duration = .seconds(119)
    /// …and the server answers 504 itself after this.
    public static let serverCompletion: Duration = .seconds(120)
    /// How long a website waits for the approval prompt.
    public static let approval: Duration = .seconds(60)

    public static func server(for action: DictationAction) -> Duration {
        action == .stopAndWait || action == .wait ? serverCompletion : acknowledgement
    }
    public static func server(for request: DictationRequest) -> Duration {
        request.waits ? serverCompletion : acknowledgement
    }
}

/// What the dictation coordinator provides the Local API.
///
/// - `handleDictation` answers the dictation routes. It runs off the main actor's caller (the
///   server awaits it); an implementation isolated to the main actor is fine. Answer
///   `ControlReply.expired` when `request.isExpired`. Normal actions must answer at once (the
///   server gives up after 3 s with 503); `stopAndWait` answers when the paste was dispatched
///   (`pasted`), or with 409/422/500, or `completionTimedOut` after `ControlTimeouts.completion`
///   (the server gives up after 120 s with 504). `DictationCoordinator.control` and `stopAndWait`
///   make React's decisions; `CoordinatorControlHandler` is the app's handler. A `stop` with a
///   `session` waits like `stopAndWait` and answers with that session's transcript; a `wait`
///   answers the same without stopping the recording.
/// - `statusSnapshot()` returns the latest published snapshot without waiting for the main
///   actor (keep it in a `StatusBoard`); nil before the first one. The server adds `keyboard`.
public protocol ControlHandler: Sendable {
    func handleDictation(_ request: DictationRequest) async -> ControlReply
    func statusSnapshot() -> StatusSnapshot?
}

/// The latest `/status` snapshot behind a lock: the coordinator publishes on every change, and
/// the server reads it from any thread (Tauri's `publish_status` and `Control.snapshot`).
public final class StatusBoard: Sendable {
    private let snapshot = Mutex<StatusSnapshot?>(nil)
    public init() {}
    public func publish(_ value: StatusSnapshot) { snapshot.withLock { $0 = value } }
    public var current: StatusSnapshot? { snapshot.withLock { $0 } }
}
