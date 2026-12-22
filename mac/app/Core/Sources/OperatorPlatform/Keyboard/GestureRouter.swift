import Foundation
import OperatorCore
import Synchronization

/// A gesture for the coordinator.
public struct GestureEvent: Hashable, Sendable {
    public var gesture: KeyboardGesture
    /// Milliseconds since 1970, the clock operator-native uses.
    public var at: Double
    /// The fast start path already sent `record` with this ID: adopt it, or cancel it by ID.
    public var requestID: String?
    /// The fast stop path already wrote `stop` to operator-native: the coordinator does not send it again.
    public var stopSent = false

    public init(gesture: KeyboardGesture, at: Double, requestID: String? = nil, stopSent: Bool = false) {
        self.gesture = gesture
        self.at = at
        self.requestID = requestID
        self.stopSent = stopSent
    }
}

/// Turns gestures from the event tap thread and the Carbon handler (main thread) into events, and
/// runs the fast start and stop paths first. `fastStart` and `fastStop` are called synchronously on
/// the calling thread, before `deliver`, so the app can write `record` or `stop` to operator-native
/// before the main actor sees the gesture.
public final class GestureRouter: Sendable {
    private let gate = Mutex(FastStartGate())
    private let fastStart: @Sendable (FastStartRecord) -> Void
    private let fastStop: @Sendable () -> Bool
    private let deliver: @Sendable (GestureEvent) -> Void
    private let cue: @Sendable (NativeRequest) -> Void

    /// `fastStart`: write the `record` (source "hotkey") to the helper; keep it short, it runs on
    /// the keyboard thread. `fastStop`: write `stop` to a running helper, also on the keyboard
    /// thread; true when it was written. `deliver`: hop to the coordinator. `cue`: write `warmOutput` or
    /// `stopTone` to the helper, also on the keyboard thread: the sounds follow the keys, never the
    /// coordinator or a connection.
    public init(fastStart: @escaping @Sendable (FastStartRecord) -> Void,
                fastStop: @escaping @Sendable () -> Bool = { false },
                deliver: @escaping @Sendable (GestureEvent) -> Void,
                cue: @escaping @Sendable (NativeRequest) -> Void = { _ in }) {
        self.fastStart = fastStart
        self.fastStop = fastStop
        self.deliver = deliver
        self.cue = cue
    }

    /// The shortcut's key went down (the first tap of a double tap, or a finishing tap): wake the
    /// audio output, which over Bluetooth takes 300–700 ms, so the tone plays on time.
    public func shortcutPressed() {
        if gate.withLock({ $0.wakesOutput }) { cue(.warmOutput) }
    }

    /// The coordinator publishes whether it would accept a recording (Rust `set_activation`).
    /// Nil turns the fast path off.
    public func publish(_ snapshot: ActivationSnapshot?) {
        gate.withLock { $0.snapshot = snapshot }
    }

    public func emit(_ gesture: KeyboardGesture) {
        let at = Date().timeIntervalSince1970 * 1000
        let record = gate.withLock { $0.begin(gesture, at: at) }
        if let record { fastStart(record) }
        let (tone, stop) = gate.withLock { gate in
            let stop = gate.stops(gesture)
            return (gate.finishes(gesture), stop)
        }
        // The tone first, as before: operator-native plays it at once and skips its own at the stop.
        if tone { cue(.stopTone(.init(at: at))) }
        let stopSent = stop && fastStop()
        deliver(GestureEvent(gesture: gesture, at: at, requestID: record?.requestID, stopSent: stopSent))
    }
}
