import Carbon.HIToolbox
import OperatorCore
import Synchronization

/// The hot key state other threads read: the event tap (is Escape or Return reserved now?) and
/// `/status`.
public final class HotKeyState: Sendable {
    struct Snapshot {
        var escape = KeyboardStatus.HotKey()
        var shortcut = KeyboardStatus.HotKey()
        var submitRegistered = false
    }
    private let snapshot = Mutex(Snapshot())

    public init() {}

    public var escape: KeyboardStatus.HotKey { snapshot.withLock { $0.escape } }
    public var shortcut: KeyboardStatus.HotKey { snapshot.withLock { $0.shortcut } }
    /// Return and keypad Enter are registered for "submit".
    public var submitRegistered: Bool { snapshot.withLock { $0.submitRegistered } }

    func update(_ change: (inout Snapshot) -> Void) { snapshot.withLock { change(&$0) } }
}

public struct HotKeyRegistrationError: Error, Equatable, Sendable {
    public var message: String
}

/// Carbon hot keys, so macOS consumes the keystroke instead of passing it to the focused app:
/// Escape (ID 1) while capturing or during command work, the recorded combination (ID 2), Return
/// (ID 3) and keypad Enter (ID 4) while recording. One handler on the application target serves
/// all four; it answers eventNotHandledErr for other signatures. Main thread only.
@MainActor
public final class HotKeys {
    public let state: HotKeyState
    private let router: GestureRouter
    private let callback: HotKeyCallback
    private var handler: EventHandlerRef?
    private var escapeKey: EventHotKeyRef?
    private var submitKeys: [EventHotKeyRef] = []
    /// The shortcut's combination, if it is one.
    private var wanted: HotKeyBinding?
    /// What Carbon has registered now.
    private var combination: (key: EventHotKeyRef, binding: HotKeyBinding)?
    /// The shortcut recorder listens: nothing is registered meanwhile.
    private var suspended = false
    /// The combination is down (ignores key repeat).
    private var down = false

    static let signature: OSType = 0x6F66_6964 // "ofid"
    private static let keyboardClass: OSType = 0x6B65_7962 // 'keyb'
    private static let pressed: UInt32 = 5 // kEventHotKeyPressed
    private static let released: UInt32 = 6 // kEventHotKeyReleased

    public init(state: HotKeyState = HotKeyState(), router: GestureRouter) {
        self.state = state
        self.router = router
        callback = HotKeyCallback()
        callback.owner = self
    }

    // MARK: The recorded combination

    /// Registers the shortcut's combination (or none for other kinds). On failure the previous
    /// registration stays and the error says why.
    public func apply(_ shortcut: Shortcut) throws(HotKeyRegistrationError) {
        let previous = wanted
        wanted = HotKeyBinding(shortcut)
        do throws(HotKeyRegistrationError) {
            try sync()
        } catch {
            wanted = previous
            try? sync()
            throw error
        }
    }

    /// The shortcut recorder: unregister the combination while it listens (so the same keys can be
    /// recorded again), register it again afterwards.
    public func suspend(_ suspended: Bool) {
        self.suspended = suspended
        try? sync()
    }

    private func sync() throws(HotKeyRegistrationError) {
        let target = suspended ? nil : wanted
        if combination?.binding.combo == target?.combo {
            // Same keys (or none): only press/hold may have changed.
            if let current = combination, let target { combination = (current.key, target) }
            return
        }
        if let current = combination {
            let code = UnregisterEventHotKey(current.key)
            combination = nil
            down = false
            state.update { $0.shortcut = KeyboardStatus.HotKey(registered: false, error: code) }
        }
        guard let target else { return }
        try installHandler { code in self.state.update { $0.shortcut.error = code } }
        var key: EventHotKeyRef?
        let code = RegisterEventHotKey(UInt32(target.combo.code), target.combo.modifiers.carbon,
                                       EventHotKeyID(signature: Self.signature, id: HotKeyID.combination.rawValue),
                                       GetApplicationEventTarget(), 0, &key)
        state.update { $0.shortcut = KeyboardStatus.HotKey(registered: code == noErr && key != nil, error: code) }
        guard code == noErr, let key else { throw HotKeyRegistrationError(message: HotKeyError.message(code: code)) }
        combination = (key, target)
        down = false
    }

    // MARK: Escape, Return and keypad Enter

    /// Reserves Escape and Return/Enter for the dictation state (`KeyReservation`).
    public func reserve(_ reservation: KeyReservation) {
        if !reservation.submit && !submitKeys.isEmpty {
            for key in submitKeys { UnregisterEventHotKey(key) }
            submitKeys = []
            state.update { $0.submitRegistered = false }
        }
        if !reservation.escape {
            if let key = escapeKey {
                let code = UnregisterEventHotKey(key)
                state.update { $0.escape.error = code }
                if code == noErr {
                    escapeKey = nil
                    state.update { $0.escape.registered = false }
                }
            }
            return
        }
        if escapeKey != nil && (!reservation.submit || !submitKeys.isEmpty) { return }
        do throws(HotKeyRegistrationError) {
            try installHandler { code in self.state.update { $0.escape.error = code } }
        } catch { return }
        let target = GetApplicationEventTarget()
        if escapeKey == nil {
            var key: EventHotKeyRef?
            let code = RegisterEventHotKey(UInt32(KeyCode.escape), 0,
                                           EventHotKeyID(signature: Self.signature, id: HotKeyID.escape.rawValue),
                                           target, 0, &key)
            state.update { $0.escape.error = code }
            if code == noErr, let key {
                escapeKey = key
                state.update { $0.escape.registered = true }
            }
        }
        if reservation.submit && submitKeys.isEmpty {
            for id in [HotKeyID.returnKey, .keypadEnter] {
                var key: EventHotKeyRef?
                if RegisterEventHotKey(UInt32(id.keyCode!), 0, EventHotKeyID(signature: Self.signature, id: id.rawValue),
                                       target, 0, &key) == noErr, let key {
                    submitKeys.append(key)
                }
            }
            state.update { $0.submitRegistered = !submitKeys.isEmpty }
        }
    }

    // MARK: The handler

    /// Installs the one handler once; it lives as long as this object.
    private func installHandler(onError: (Int32) -> Void) throws(HotKeyRegistrationError) {
        guard handler == nil else { return }
        var types = [EventTypeSpec(eventClass: Self.keyboardClass, eventKind: Self.pressed),
                     EventTypeSpec(eventClass: Self.keyboardClass, eventKind: Self.released)]
        var installed: EventHandlerRef?
        let code = InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let event, let data else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let read = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                         nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard read == noErr, id.signature == HotKeys.signature, let hotKey = HotKeyID(rawValue: id.id) else {
                return OSStatus(eventNotHandledErr)
            }
            let kind: HotKeyEventKind = GetEventKind(event) == HotKeys.pressed ? .pressed : .released
            Unmanaged<HotKeyCallback>.fromOpaque(data).takeUnretainedValue().fire(hotKey, kind)
            return noErr
        }, types.count, &types, Unmanaged.passUnretained(callback).toOpaque(), &installed)
        guard code == noErr else {
            onError(code)
            throw HotKeyRegistrationError(message: HotKeyError.message(code: code))
        }
        handler = installed
    }

    fileprivate func handle(_ id: HotKeyID, _ kind: HotKeyEventKind) {
        let gesture: KeyboardGesture? = switch id {
        case .combination: combination.flatMap { current in current.binding.gesture(kind, down: &down) }
        default: kind == .pressed ? id.pressGesture : nil
        }
        if let gesture { router.emit(gesture) }
    }

    /// Unregisters everything and removes the handler.
    public func invalidate() {
        reserve(.none)
        wanted = nil
        try? sync()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}

/// The handler's user data: Carbon calls it on the main thread, which owns `HotKeys`.
private final class HotKeyCallback: @unchecked Sendable {
    weak var owner: HotKeys?

    func fire(_ id: HotKeyID, _ kind: HotKeyEventKind) {
        MainActor.assumeIsolated { owner?.handle(id, kind) }
    }
}
