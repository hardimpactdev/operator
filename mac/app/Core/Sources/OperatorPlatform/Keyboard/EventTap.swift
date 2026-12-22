import CoreGraphics
import Foundation
import OperatorCore
import Synchronization

/// The passive (listen-only) session event tap on its own thread and run loop. It feeds key downs
/// and flags changes to `KeyboardEngine` and never consumes an event. Without permission it checks
/// again every 2 s; a healthy tap rechecks every 30 s, and `status()` wakes it at once when
/// permission is gone. A tap macOS disabled (timeout, user input) is enabled again.
public final class EventTap: Sendable {
    private let engine: Mutex<KeyboardEngine>
    private let hotKeys: HotKeyState
    private let router: GestureRouter
    private let onRecorded: @Sendable (RecordedShortcut) -> Void
    private let onStatus: @Sendable (KeyboardStatus) -> Void
    private let running = Atomic<Bool>(false)
    /// Each `start()` gets a number; an older thread still asleep after `stop()` then ends.
    private let generation = Atomic<Int>(0)
    private let active = Atomic<Bool>(false)
    private let loop = Mutex<RunLoopHandle?>(nil)
    private let holdQueue = DispatchQueue(label: "com.nckrtl.operator.keyboard.hold")
    private let diagnosticQueue = DispatchQueue(label: "com.nckrtl.operator.keyboard.diagnostics", qos: .utility)
    // Only test-audio launches record shortcut diagnostics. Never log typed text or key codes.
    private let diagnosticLog: HelperLog? = ProcessInfo.processInfo.environment["OPERATOR_TEST_AUDIO"] == nil ? nil
        : HelperLog(directory: ProductIdentity.dataURL(home: FileManager.default.homeDirectoryForCurrentUser))

    /// `onRecorded`: the shortcut recorder finished; the app sends it to Settings and calls
    /// `HotKeys.suspend(false)`. `onStatus`: the tap started or stopped (Rust `keyboardPermissions`).
    public init(shortcut: Shortcut = .default, commandsEnabled: Bool = false, hotKeys: HotKeyState,
                router: GestureRouter, onRecorded: @escaping @Sendable (RecordedShortcut) -> Void,
                onStatus: @escaping @Sendable (KeyboardStatus) -> Void) {
        engine = Mutex(KeyboardEngine(shortcut: shortcut, commandsEnabled: commandsEnabled))
        self.hotKeys = hotKeys
        self.router = router
        self.onRecorded = onRecorded
        self.onStatus = onStatus
    }

    // MARK: Settings

    public func set(shortcut: Shortcut) { engine.withLock { $0.set(shortcut: shortcut) } }
    /// Voice commands on or off: off, the chord does nothing.
    public func set(commandsEnabled: Bool) { engine.withLock { $0.commandsEnabled = commandsEnabled } }
    /// Starts or stops the shortcut recorder. Also call `HotKeys.suspend(active)`.
    public func recordShortcut(_ active: Bool) { engine.withLock { $0.recordShortcut(active) } }

    // MARK: Status

    /// The event tap is installed and listening.
    public var isActive: Bool { active.load(ordering: .relaxed) }

    /// The keyboard state for `/status`. Wakes the tap thread when permission was revoked.
    public func status() -> KeyboardStatus {
        let accessibility = KeyboardPermissions.accessibility
        let inputMonitoring = KeyboardPermissions.inputMonitoring
        if isActive && !accessibility && !inputMonitoring {
            loop.withLock { $0?.stop() }
        }
        return KeyboardStatus(accessibility: accessibility, inputMonitoring: inputMonitoring, hotkey: isActive,
                              secureInput: KeyboardPermissions.secureInput, escapeShortcut: hotKeys.escape,
                              shortcutHotkey: hotKeys.shortcut)
    }

    // MARK: The thread

    public func start() {
        guard !running.exchange(true, ordering: .relaxed) else { return }
        let current = generation.add(1, ordering: .relaxed).newValue
        let thread = Thread { [self] in run(current) }
        thread.name = "Operator keyboard"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    public func stop() {
        running.store(false, ordering: .relaxed)
        loop.withLock { $0?.stop() }
    }

    private func setActive(_ value: Bool) {
        active.store(value, ordering: .relaxed)
        onStatus(status())
    }

    private func run(_ current: Int) {
        func isCurrent() -> Bool { running.load(ordering: .relaxed) && generation.load(ordering: .relaxed) == current }
        while isCurrent() {
            guard KeyboardPermissions.canListen else {
                setActive(false)
                Thread.sleep(forTimeInterval: KeyboardPermissions.missingRecheck)
                continue
            }
            let context = TapContext(owner: self)
            let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            guard let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
                callback: { _, type, event, data in
                    if let data { Unmanaged<TapContext>.fromOpaque(data).takeUnretainedValue().receive(type, event) }
                    return Unmanaged.passUnretained(event)
                },
                userInfo: Unmanaged.passUnretained(context).toOpaque()),
                let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            else {
                setActive(false)
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            context.port = port
            let runLoop = CFRunLoopGetCurrent()!
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            loop.withLock { $0 = RunLoopHandle(runLoop: runLoop) }
            setActive(true)
            // Events are handled inside the run loop; it returns only to recheck.
            while isCurrent() && KeyboardPermissions.canListen {
                CFRunLoopRunInMode(.defaultMode, KeyboardPermissions.healthyRecheck, false)
            }
            loop.withLock { $0 = nil }
            CGEvent.tapEnable(tap: port, enable: false)
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFMachPortInvalidate(port)
            withExtendedLifetime(context) {}
            setActive(false)
            if isCurrent() { Thread.sleep(forTimeInterval: 1) }
        }
    }

    // MARK: Events

    /// A key down or flags change as plain values; nil for other event types.
    static func keyEvent(type: CGEventType, event: CGEvent) -> KeyEvent? {
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = ModifierFlags(rawValue: event.flags.rawValue)
        switch type {
        case .keyDown: return .keyDown(code: code, flags: flags)
        case .flagsChanged: return .flagsChanged(code: code, flags: flags)
        default: return nil
        }
    }

    fileprivate func receive(_ event: KeyEvent) {
        let escapeRegistered = hotKeys.escape.registered
        let submitRegistered = hotKeys.submitRegistered
        let time = ProcessInfo.processInfo.systemUptime
        let output = engine.withLock { engine in
            engine.escapeRegistered = escapeRegistered
            engine.submitRegistered = submitRegistered
            return engine.handle(event, at: time)
        }
        if case .flagsChanged(let code, let flags) = event,
           let key = [ModifierKey.rightOption, .rightCommand].first(where: { $0.code == code }) {
            let name = key == .rightOption ? "right Option" : "right Command"
            diagnose("\(name) \(key.isDown(flags) ? "down" : "up") flags=\(flags.rawValue) gestures=\(output.gestures.map(\.rawValue).joined(separator: ","))")
        } else if !output.gestures.isEmpty {
            diagnose("gestures=\(output.gestures.map(\.rawValue).joined(separator: ","))")
        }
        if case .flagsChanged(let code, let flags) = event,
           let key = engine.withLock({ $0.shortcut.modifierKey }), key.code == code, key.isDown(flags) {
            router.shortcutPressed()
        }
        if let recorded = output.recorded { onRecorded(recorded) }
        for gesture in output.gestures { router.emit(gesture) }
        // A hold starts once the key stays down alone for the hold delay.
        if let generation = output.holdTimer {
            holdQueue.asyncAfter(deadline: .now() + GestureTiming.holdDelay) { [self] in
                if let started = engine.withLock({ $0.holdDue(generation: generation) }) { router.emit(started) }
            }
        }
    }

    /// macOS disabled the tap: presses in flight may be lost, so forget them.
    fileprivate func tapWasDisabled() {
        diagnose("event tap disabled; reset in-flight presses and re-enable")
        engine.withLock { $0.reset() }
    }

    private func diagnose(_ message: @autoclosure () -> String) {
        guard let diagnosticLog else { return }
        let text = message(), at = Date()
        // File I/O must never delay the event tap itself.
        diagnosticQueue.async { diagnosticLog.append("keyboard", text, at: at) }
    }
}

/// The tap callback's user data. Only the tap thread touches `port`.
private final class TapContext: @unchecked Sendable {
    let owner: EventTap
    var port: CFMachPort?

    init(owner: EventTap) { self.owner = owner }

    func receive(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            owner.tapWasDisabled()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        if let keyEvent = EventTap.keyEvent(type: type, event: event) { owner.receive(keyEvent) }
    }
}

/// A run loop other threads may stop (CFRunLoopStop is thread-safe).
private struct RunLoopHandle: @unchecked Sendable {
    let runLoop: CFRunLoop
    func stop() { CFRunLoopStop(runLoop) }
}
