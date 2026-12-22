import Testing
@testable import OperatorCore

// The dictation shortcut (default double-tap right ⌥) and the command chord (right ⌥ + right ⌘)
// in one product. New with the native port; the engine tests cover the tap's Escape and Return rules.

private let option = ModifierKey.rightOption.flags
private let command = ModifierKey.rightCommand.flags

private func press(_ e: inout KeyboardEngine, _ key: ModifierKey, _ held: ModifierFlags = [], _ t: Double) -> [KeyboardGesture] {
    e.handle(.flagsChanged(code: key.code, flags: held.union(key.flags)), at: t).gestures
}
private func release(_ e: inout KeyboardEngine, _ key: ModifierKey, _ held: ModifierFlags = [], _ t: Double) -> [KeyboardGesture] {
    e.handle(.flagsChanged(code: key.code, flags: held), at: t).gestures
}
private func tap(_ e: inout KeyboardEngine, _ t: Double, key: ModifierKey = .rightOption) -> [KeyboardGesture] {
    press(&e, key, [], t) + release(&e, key, [], t + 0.05)
}
private func chord(_ e: inout KeyboardEngine, _ t: Double, duration: Double = 0.15) -> [KeyboardGesture] {
    press(&e, .rightOption, [], t) + press(&e, .rightCommand, option, t + 0.05)
        + release(&e, .rightCommand, option, t + duration - 0.05) + release(&e, .rightOption, [], t + duration)
}

@Test(arguments: [false, true])
func a_tap_before_the_chord_never_pairs_with_its_option(commandsEnabled: Bool) {
    var e = KeyboardEngine(commandsEnabled: commandsEnabled)
    #expect(tap(&e, 1.0) == [.single])
    // The chord's right ⌥ press and release come within 350 ms of that tap.
    #expect(chord(&e, 1.1) == (commandsEnabled ? [.commandChord] : []))
    // The chord cleared the earlier tap: the next tap is a first tap, not a double.
    #expect(tap(&e, 1.3) == [.single])
    #expect(tap(&e, 1.45) == [.double])
}

@Test(arguments: [false, true])
func a_tap_after_the_chord_is_a_first_tap(commandsEnabled: Bool) {
    var e = KeyboardEngine(commandsEnabled: commandsEnabled)
    _ = chord(&e, 1.0)
    #expect(tap(&e, 1.2) == [.single])
}

@Test func a_double_tap_never_fires_the_chord() {
    var e = KeyboardEngine(commandsEnabled: true)
    #expect(tap(&e, 1.0) + tap(&e, 1.2) == [.single, .double])
    #expect(tap(&e, 1.5) == [.single])
}

@Test(arguments: [false, true])
func a_slow_chord_is_nothing(commandsEnabled: Bool) {
    var e = KeyboardEngine(commandsEnabled: commandsEnabled)
    #expect(chord(&e, 1.0, duration: 0.6) == [])
    #expect(tap(&e, 2.0) + tap(&e, 2.2) == [.single, .double])
}

@Test func commands_off_the_chord_does_nothing_with_any_shortcut() {
    for name in ["double:rightOption", "double:rightCommand", "double:leftOption", "hold:fn", "press:control+option+key49"] {
        var e = KeyboardEngine(shortcut: Shortcut(parsing: name)!, commandsEnabled: false)
        #expect(chord(&e, 1.0) == [], "\(name)")
    }
}

@Test func commands_on_the_chord_fires_with_every_shortcut_that_does_not_hold_a_chord_key() {
    for name in ["double:rightOption", "double:rightCommand", "double:leftOption", "hold:fn", "hold:leftOption",
                 "press:control+option+key49", "hold:control+key2"] {
        var e = KeyboardEngine(shortcut: Shortcut(parsing: name)!, commandsEnabled: true)
        #expect(chord(&e, 1.0) == [.commandChord], "\(name)")
    }
    // A legacy stored hold of a chord key keeps the chord off; such a shortcut is refused anyway.
    for name in ["hold:rightOption", "hold:rightCommand"] {
        var e = KeyboardEngine(shortcut: Shortcut(parsing: name)!, commandsEnabled: true)
        #expect(!chord(&e, 1.0).contains(.commandChord), "\(name)")
        #expect(Shortcut(parsing: name)!.conflict != nil)
    }
}

@Test func the_chord_never_starts_a_right_option_hold() {
    // hold:leftOption is a valid shortcut; the chord leaves it alone and the hold timer finds nothing.
    var e = KeyboardEngine(shortcut: .hold(.leftOption), commandsEnabled: true)
    let first = e.handle(.flagsChanged(code: 61, flags: option), at: 1.0)
    #expect(first.holdTimer == nil)
    #expect(chord(&e, 1.0) == [.commandChord])
}

@Test func turning_commands_on_takes_effect_without_losing_a_tap() {
    var e = KeyboardEngine(commandsEnabled: false)
    #expect(tap(&e, 1.0) == [.single])
    e.commandsEnabled = true
    #expect(tap(&e, 1.2) == [.double], "the machine kept its state")
    #expect(chord(&e, 2.0) == [.commandChord])
    e.commandsEnabled = false
    #expect(chord(&e, 3.0) == [])
}

@Test func a_key_typed_during_the_chord_cancels_it() {
    var e = KeyboardEngine(commandsEnabled: true)
    _ = press(&e, .rightOption, [], 1.0)
    _ = press(&e, .rightCommand, option, 1.05)
    #expect(e.handle(.keyDown(code: 8, flags: option.union(command)), at: 1.07).gestures == [])
    _ = release(&e, .rightCommand, option, 1.1)
    #expect(release(&e, .rightOption, [], 1.15) == [])
}

// MARK: The engine: recorder, Escape and Return

@Test func escape_cancels_only_when_its_hot_key_is_not_registered() {
    var e = KeyboardEngine()
    #expect(e.handle(.keyDown(code: 53, flags: []), at: 1.0).gestures == [.cancel])
    e.escapeRegistered = true
    #expect(e.handle(.keyDown(code: 53, flags: []), at: 2.0).gestures == [], "Carbon sends it")
}

@Test func escape_during_a_started_hold_cancels_then_ends_the_hold() {
    var e = KeyboardEngine(shortcut: .hold(.fn))
    let output = e.handle(.flagsChanged(code: 63, flags: .function), at: 1.0)
    #expect(e.holdDue(generation: output.holdTimer!) == .holdStart)
    #expect(e.handle(.keyDown(code: 53, flags: .function), at: 1.5).gestures == [.cancel, .holdCancel])
    #expect(e.handle(.flagsChanged(code: 63, flags: []), at: 1.6).gestures == [])
}

@Test func return_reserved_for_submit_does_not_cancel_a_held_shortcut() {
    for code in [36, 76] {
        var e = KeyboardEngine(shortcut: .hold(.leftCommand))
        e.submitRegistered = true
        let output = e.handle(.flagsChanged(code: 55, flags: ModifierKey.leftCommand.flags), at: 1.0)
        #expect(e.holdDue(generation: output.holdTimer!) == .holdStart)
        #expect(e.handle(.keyDown(code: code, flags: ModifierKey.leftCommand.flags), at: 1.5).gestures == [])
        #expect(e.handle(.flagsChanged(code: 55, flags: []), at: 2.0).gestures == [.holdEnd])
    }
    // Not reserved: Return is another key, so the hold is cancelled.
    var e = KeyboardEngine(shortcut: .hold(.leftCommand))
    let output = e.handle(.flagsChanged(code: 55, flags: ModifierKey.leftCommand.flags), at: 1.0)
    _ = e.holdDue(generation: output.holdTimer!)
    #expect(e.handle(.keyDown(code: 36, flags: ModifierKey.leftCommand.flags), at: 1.5).gestures == [.holdCancel])
}

@Test func the_recorder_takes_the_keys_and_starts_nothing() {
    var e = KeyboardEngine(commandsEnabled: true)
    e.recordShortcut(true)
    #expect(e.isRecordingShortcut)
    // A double tap of right ⌥ while recording: recorded, not a dictation.
    let first = e.handle(.flagsChanged(code: 61, flags: option), at: 1.0)
    #expect(first.gestures == [] && first.recorded == nil)
    let done = e.handle(.flagsChanged(code: 61, flags: []), at: 1.05)
    #expect(done.gestures == [] && done.recorded == .shortcut(.double(.rightOption)))
    #expect(!e.isRecordingShortcut, "a result ends the recording")
    // The next taps dictate again, from a fresh state.
    #expect(tap(&e, 2.0) + tap(&e, 2.2) == [.single, .double])
    // Escape while recording cancels the recording, not a dictation.
    e.recordShortcut(true)
    #expect(e.handle(.keyDown(code: 53, flags: []), at: 3.0) == KeyboardOutput(recorded: .cancelled))
    // Stopping it from Settings leaves nothing behind.
    e.recordShortcut(true)
    e.recordShortcut(false)
    #expect(tap(&e, 4.0) == [.single])
}

@Test func the_engine_starts_over_only_when_the_shortcut_changes() {
    var e = KeyboardEngine()
    #expect(tap(&e, 1.0) == [.single])
    e.set(shortcut: .double(.rightOption))
    #expect(tap(&e, 1.2) == [.double], "the same shortcut keeps the tap")
    #expect(tap(&e, 2.0) == [.single])
    e.set(shortcut: .double(.leftOption))
    #expect(tap(&e, 2.2, key: .leftOption) == [.single], "a new shortcut starts over")
}

@Test func right_option_finishes_commands_when_dictation_uses_other_keys() {
    for name in ["double:leftOption", "hold:fn", "press:control+key2"] {
        var e = KeyboardEngine(shortcut: Shortcut(parsing: name)!, commandsEnabled: true)
        #expect(tap(&e, 1.0) == [.single])
        #expect(tap(&e, 1.2) == [.single], "never a dictation double tap")
        #expect(chord(&e, 2.0) == [.commandChord], "the chord is not a finish tap")
        e.commandsEnabled = false
        #expect(tap(&e, 3.0) == [])
    }
}

@Test func typing_with_right_option_does_not_finish_a_command() {
    var e = KeyboardEngine(shortcut: .double(.leftOption), commandsEnabled: true)
    _ = press(&e, .rightOption, [], 1.0)
    _ = e.handle(.keyDown(code: 8, flags: option), at: 1.1)
    #expect(release(&e, .rightOption, [], 1.2) == [])
}
