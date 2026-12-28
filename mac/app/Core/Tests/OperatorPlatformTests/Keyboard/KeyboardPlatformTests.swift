import CoreGraphics
import OperatorCore
import Synchronization
import Testing
@testable import OperatorPlatform

// No event tap, no hot key and no posted event: these run without Accessibility or Input Monitoring.

/// Creating a key event needs the window server; without a login session the call never returns.
/// scripts/test-ci.sh leaves these to scripts/test-session.sh, by this name.
@Suite struct WindowServerTests {
    @Test func paste_is_command_v_down_and_up() throws {
        let events = try KeySender.events(code: KeyCode.v, flags: .maskCommand, failure: "x")
        #expect(events.count == 2)
        #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [9, 9])
        #expect(events.map { $0.type } == [.keyDown, .keyUp])
        #expect(events.allSatisfy { $0.flags == .maskCommand })
    }

    @Test func return_has_no_modifier() throws {
        let events = try KeySender.events(code: KeyCode.returnKey, flags: [], failure: "x")
        #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [36, 36])
        #expect(events.allSatisfy { $0.flags.isEmpty })
    }

    @Test func tap_events_become_plain_key_events() throws {
        let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
        down.flags = CGEventFlags(rawValue: 0x80040)
        #expect(EventTap.keyEvent(type: .keyDown, event: down)
            == .keyDown(code: 49, flags: [.option, .rightOption]))
        let flags = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 54, keyDown: true))
        flags.flags = CGEventFlags(rawValue: 0x100010)
        #expect(EventTap.keyEvent(type: .flagsChanged, event: flags)
            == .flagsChanged(code: 54, flags: ModifierKey.rightCommand.flags))
        #expect(EventTap.keyEvent(type: .keyUp, event: down) == nil)
    }
}

@Test func the_fast_start_runs_before_delivery_with_the_same_id() {
    let log = Mutex<[String]>([])
    let router = GestureRouter(
        fastStart: { record in log.withLock { $0.append("record \(record.requestID) command=\(record.command)") } },
        deliver: { event in log.withLock { $0.append("\(event.gesture.rawValue) \(event.requestID ?? "-")") } })
    // Nothing published: the coordinator decides.
    router.emit(.double)
    router.publish(ActivationSnapshot(armable: true, voiceCommands: true))
    router.emit(.commandChord)
    router.emit(.single)
    let lines = log.withLock { $0 }
    #expect(lines.count == 4)
    #expect(lines[0] == "double -")
    #expect(lines[1].hasPrefix("record hotkey-") && lines[1].hasSuffix("command=true"))
    let id = lines[1].split(separator: " ")[1]
    #expect(lines[2] == "command \(id)")
    #expect(lines[3] == "single -")
}

@Test func the_tones_follow_the_keys() {
    let cues = Mutex<[String]>([])
    let router = GestureRouter(fastStart: { _ in }, deliver: { _ in }, cue: { request in cues.withLock { $0.append(request.action) } })
    // Nothing published, or sounds off: no cue.
    router.shortcutPressed()
    router.publish(ActivationSnapshot(armable: true, voiceCommands: false, sounds: false))
    router.shortcutPressed()
    #expect(cues.withLock { $0 }.isEmpty)
    // Idle with sounds: a press wakes the output; a tap while not recording plays no stop tone.
    router.publish(ActivationSnapshot(armable: true, voiceCommands: false))
    router.shortcutPressed()
    router.emit(.single)
    #expect(cues.withLock { $0 } == ["warmOutput"])
    // Recording: the finishing tap plays the stop tone once; a hold cancel never does.
    router.publish(ActivationSnapshot(armable: false, voiceCommands: false, recording: true))
    router.emit(.holdCancel)
    router.emit(.single)
    router.emit(.single)
    #expect(cues.withLock { $0 } == ["warmOutput", "stopTone"])
}

@Test func a_finishing_gesture_stops_from_the_keyboard_thread_once() {
    let log = Mutex<[String]>([])
    let router = GestureRouter(
        fastStart: { _ in },
        fastStop: { log.withLock { $0.append("stop") }; return true },
        deliver: { event in log.withLock { $0.append("\(event.gesture.rawValue) sent=\(event.stopSent)") } },
        cue: { request in log.withLock { $0.append(request.action) } })
    // Nothing published, or not stoppable: the coordinator stops.
    router.emit(.single)
    router.publish(ActivationSnapshot(armable: false, voiceCommands: false, recording: true))
    router.emit(.single)
    #expect(log.withLock { $0 } == ["single sent=false", "stopTone", "single sent=false"])
    log.withLock { $0 = [] }
    // Recording: the tone, then the stop, once; Escape and a hold cancel never stop here.
    router.publish(ActivationSnapshot(armable: false, voiceCommands: false, recording: true, stoppable: true))
    router.emit(.cancel)
    router.emit(.holdCancel)
    #expect(log.withLock { $0 } == ["stopTone", "escape sent=false", "holdCancel sent=false"])
    log.withLock { $0 = [] }
    router.publish(ActivationSnapshot(armable: false, voiceCommands: false, sounds: false, recording: true, stoppable: true))
    router.emit(.holdEnd)
    router.emit(.single)
    #expect(log.withLock { $0 } == ["stop", "holdEnd sent=true", "single sent=false"])
    log.withLock { $0 = [] }
    // A caller session is not finished by Return; a helper that is not running gets no fast stop.
    router.publish(ActivationSnapshot(armable: false, voiceCommands: false, sounds: false, recording: true, stoppable: true, callerSession: true))
    router.emit(.submit)
    #expect(log.withLock { $0 } == ["submit sent=false"])
    let idle = GestureRouter(fastStart: { _ in }, fastStop: { false }, deliver: { event in log.withLock { $0.append("sent=\(event.stopSent)") } })
    idle.publish(ActivationSnapshot(armable: false, voiceCommands: false, recording: true, stoppable: true))
    idle.emit(.single)
    #expect(log.withLock { $0 }.last == "sent=false")
}

@Test func hot_key_state_starts_unregistered() {
    let state = HotKeyState()
    #expect(state.escape == KeyboardStatus.HotKey(registered: false, error: 0))
    #expect(state.shortcut == KeyboardStatus.HotKey(registered: false, error: 0))
    #expect(!state.submitRegistered)
}
