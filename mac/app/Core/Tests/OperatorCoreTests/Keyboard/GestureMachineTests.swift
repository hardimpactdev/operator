import Testing
@testable import OperatorCore

// Ported from mac/src-tauri/src/keyboard.rs. Cover commands enabled and disabled.

private let optionDown = ModifierFlags(rawValue: 0x80040)
private let commandDown = ModifierFlags(rawValue: 0x100010)

private func tap(_ g: inout GestureMachine, _ t: Double) -> KeyboardGesture? {
    #expect(g.trigger(down: true, other: false, time: t) == nil)
    return g.trigger(down: false, other: false, time: t + 0.05)
}
private func press(_ g: inout GestureMachine, _ key: ModifierKey, _ t: Double) -> KeyboardGesture? {
    g.flags(code: key.code, flags: key.flags, time: t)
}
private func release(_ g: inout GestureMachine, _ key: ModifierKey, _ t: Double) -> KeyboardGesture? {
    g.flags(code: key.code, flags: [], time: t)
}
private func doubleTap(_ g: inout GestureMachine, _ key: ModifierKey, _ t: Double) -> [KeyboardGesture?] {
    [press(&g, key, t), release(&g, key, t + 0.05), press(&g, key, t + 0.15), release(&g, key, t + 0.2)]
}
/// Right Option + right Command, pressed and released in the given orders.
private func chord(_ g: inout GestureMachine, at t: Double, optionFirst: Bool = true,
                   optionReleasedFirst: Bool = true) -> [KeyboardGesture?] {
    [g.flags(code: optionFirst ? 61 : 54, flags: optionFirst ? optionDown : commandDown, time: t),
     g.flags(code: optionFirst ? 54 : 61, flags: optionDown.union(commandDown), time: t + 0.05),
     g.flags(code: optionReleasedFirst ? 61 : 54, flags: optionReleasedFirst ? commandDown : optionDown, time: t + 0.1),
     g.flags(code: optionReleasedFirst ? 54 : 61, flags: [], time: t + 0.15)]
}

@Test func right_modifier_chord_in_either_order_emits_once_after_release() {
    for optionFirst in [true, false] {
        for optionReleasedFirst in [true, false] {
            var g = GestureMachine(commandsEnabled: true)
            #expect(chord(&g, at: 1.0, optionFirst: optionFirst, optionReleasedFirst: optionReleasedFirst)
                == [nil, nil, nil, .commandChord])
            #expect(g.flags(code: 61, flags: optionDown, time: 1.2) == nil)
            #expect(g.flags(code: 61, flags: [], time: 1.25) == .single)
        }
    }
}

@Test func operator_ignores_the_command_chord_and_its_keys_are_no_taps() {
    var g = GestureMachine(commandsEnabled: false)
    #expect(g.flags(code: 61, flags: optionDown, time: 1.0) == nil)
    #expect(g.flags(code: 54, flags: optionDown.union(commandDown), time: 1.05) == nil)
    #expect(g.flags(code: 54, flags: optionDown, time: 1.1) == nil)
    #expect(g.flags(code: 61, flags: [], time: 1.15) == nil)
    // A real double tap right after still works.
    #expect(tap(&g, 2.0) == .single)
    #expect(tap(&g, 2.2) == .double)
}

@Test(arguments: [false, true])
func command_chord_rejects_typing_extra_modifiers_and_holds(commandsEnabled: Bool) {
    for mode in 0..<3 {
        var g = GestureMachine(commandsEnabled: commandsEnabled)
        _ = g.flags(code: 61, flags: ModifierFlags(rawValue: 0x80040), time: 1.0)
        _ = g.flags(code: 54, flags: ModifierFlags(rawValue: 0x180050), time: 1.05)
        if mode == 0 { _ = g.keyDown() } // another key was typed
        if mode == 1 {
            _ = g.flags(code: 56, flags: ModifierFlags(rawValue: 0x1a0050), time: 1.08)
            _ = g.flags(code: 56, flags: ModifierFlags(rawValue: 0x180050), time: 1.09)
        }
        let end = mode == 2 ? 2.0 : 1.2
        #expect(g.flags(code: 54, flags: ModifierFlags(rawValue: 0x80040), time: end) == nil)
        #expect(g.flags(code: 61, flags: [], time: end + 0.01) == nil)
    }
}

@Test(arguments: [false, true])
func left_modifiers_never_activate_command_mode(commandsEnabled: Bool) {
    var g = GestureMachine(commandsEnabled: commandsEnabled)
    #expect(g.flags(code: 61, flags: ModifierFlags(rawValue: 0x80040), time: 1.0) == nil)
    #expect(g.flags(code: 55, flags: ModifierFlags(rawValue: 0x180048), time: 1.05) == nil)
    #expect(g.flags(code: 55, flags: ModifierFlags(rawValue: 0x80040), time: 1.1) == nil)
    #expect(g.flags(code: 61, flags: [], time: 1.15) == nil)
    #expect(g.flags(code: 58, flags: ModifierFlags(rawValue: 0x80020), time: 2.0) == nil)
    #expect(g.flags(code: 54, flags: ModifierFlags(rawValue: 0x180030), time: 2.05) == nil)
    #expect(g.flags(code: 54, flags: ModifierFlags(rawValue: 0x80020), time: 2.1) == nil)
    #expect(g.flags(code: 58, flags: [], time: 2.15) == nil)
}

@Test func complete_taps() {
    var g = GestureMachine()
    #expect(tap(&g, 1.0) == .single)
    #expect(tap(&g, 1.2) == .double)
    #expect(tap(&g, 3.0) == .single)
}

@Test func ignore_chords_and_holds() {
    var g = GestureMachine()
    _ = g.trigger(down: true, other: false, time: 1.0)
    _ = g.other()
    #expect(g.trigger(down: false, other: false, time: 1.1) == nil)
    _ = g.trigger(down: true, other: true, time: 2.0)
    #expect(g.trigger(down: false, other: false, time: 2.1) == nil)
    _ = g.trigger(down: true, other: false, time: 3.0)
    #expect(g.trigger(down: false, other: false, time: 3.7) == nil)
}

@Test func slow_taps_do_not_start() {
    var g = GestureMachine()
    #expect(tap(&g, 1.0) == .single)
    #expect(tap(&g, 1.7) == .single)
}

@Test func every_double_tap_shortcut_starts_on_its_own_key_only() {
    for key in ModifierKey.allCases {
        var g = GestureMachine(shortcut: .double(key))
        #expect(doubleTap(&g, key, 1.0) == [nil, .single, nil, .double], "\(key)")
        for other in ModifierKey.allCases where other != key {
            #expect(doubleTap(&g, other, 3.0).allSatisfy { $0 == nil }, "\(key) reacted to \(other)")
        }
    }
}

@Test func a_tap_with_another_modifier_held_is_no_tap() {
    // Shift held while left Option is tapped (typing a character).
    var g = GestureMachine(shortcut: .double(.leftOption))
    #expect(g.flags(code: 56, flags: ModifierFlags(rawValue: 0x20002), time: 1.0) == nil)
    #expect(g.flags(code: 58, flags: ModifierFlags(rawValue: 0xa0022), time: 1.05) == nil)
    #expect(g.flags(code: 58, flags: ModifierFlags(rawValue: 0x20002), time: 1.1) == nil)
    // Fn held (arrow keys) while right Command is tapped.
    g = GestureMachine(shortcut: .double(.rightCommand))
    #expect(g.flags(code: 63, flags: ModifierFlags(rawValue: 0x800000), time: 2.0) == nil)
    #expect(g.flags(code: 54, flags: ModifierFlags(rawValue: 0x900010), time: 2.05) == nil)
    #expect(g.flags(code: 54, flags: ModifierFlags(rawValue: 0x800000), time: 2.1) == nil)
    // Left and right Option are told apart by their device bits.
    g = GestureMachine(shortcut: .double(.rightOption))
    #expect(doubleTap(&g, .leftOption, 3.0).allSatisfy { $0 == nil })
}

@Test func a_hold_starts_after_the_delay_and_release_finishes() {
    for key in ModifierKey.allCases {
        var g = GestureMachine(shortcut: .hold(key))
        #expect(press(&g, key, 1.0) == nil)
        let generation = g.pendingHold!
        #expect(g.holdDue(generation: generation) == .holdStart)
        #expect(g.holdDue(generation: generation) == nil, "starts once")
        #expect(release(&g, key, 4.0) == .holdEnd, "\(key): a long hold still ends")
        #expect(g.pendingHold == nil)
    }
}

@Test func a_short_press_in_hold_mode_is_a_tap_not_a_hold() {
    var g = GestureMachine(shortcut: .hold(.rightOption))
    #expect(press(&g, .rightOption, 1.0) == nil)
    let generation = g.pendingHold!
    #expect(release(&g, .rightOption, 1.1) == .single)
    #expect(g.holdDue(generation: generation) == nil, "the timer of a released press does nothing")
    // A later press has its own generation; the old timer cannot start it.
    #expect(press(&g, .rightOption, 2.0) == nil)
    #expect(g.holdDue(generation: generation) == nil)
    #expect(g.holdDue(generation: g.pendingHold!) == .holdStart)
}

@Test func another_key_stops_a_hold() {
    // Before the delay: no recording.
    var g = GestureMachine(shortcut: .hold(.leftOption))
    _ = press(&g, .leftOption, 1.0)
    let generation = g.pendingHold!
    #expect(g.other() == nil)
    #expect(g.holdDue(generation: generation) == nil)
    #expect(release(&g, .leftOption, 1.5) == nil)
    // After it: the recording is cancelled, and the release does not finish it.
    _ = press(&g, .leftOption, 2.0)
    #expect(g.holdDue(generation: g.pendingHold!) == .holdStart)
    #expect(g.flags(code: 56, flags: ModifierFlags(rawValue: 0xa0022), time: 2.5) == .holdCancel)
    #expect(release(&g, .leftOption, 2.6) == nil)
    // A modifier held from the start: never a hold.
    g = GestureMachine(shortcut: .hold(.fn))
    #expect(g.flags(code: 63, flags: ModifierFlags(rawValue: 0x820000), time: 3.0) == nil)
    #expect(g.pendingHold == nil)
}

@Test func the_command_chord_is_offered_only_without_a_colliding_hold() {
    #expect(Shortcut.double(.rightOption).allowsCommandChord)
    #expect(Shortcut.double(.rightCommand).allowsCommandChord)
    #expect(Shortcut.hold(.fn).allowsCommandChord)
    #expect(!Shortcut.hold(.rightOption).allowsCommandChord)
    #expect(!Shortcut.hold(.rightCommand).allowsCommandChord)
}

@Test(arguments: [false, true])
func the_chord_never_taps_a_right_command_shortcut(commandsEnabled: Bool) {
    var g = GestureMachine(shortcut: .double(.rightCommand), commandsEnabled: commandsEnabled)
    _ = g.flags(code: 61, flags: ModifierFlags(rawValue: 0x80040), time: 1.0)
    #expect(g.flags(code: 54, flags: ModifierFlags(rawValue: 0x180050), time: 1.05) == nil)
    #expect(g.flags(code: 54, flags: ModifierFlags(rawValue: 0x80040), time: 1.1) == nil)
    #expect(g.flags(code: 61, flags: [], time: 1.15) == (commandsEnabled ? .commandChord : nil))
    #expect(doubleTap(&g, .rightCommand, 2.0).last == .double)
}

@Test func every_hold_cancels_when_another_modifier_arrives() {
    for key in ModifierKey.allCases {
        let other: ModifierKey = key == .leftShift ? .rightShift : .leftShift
        var g = GestureMachine(shortcut: .hold(key))
        _ = press(&g, key, 1.0)
        #expect(g.holdDue(generation: g.pendingHold!) == .holdStart, "\(key)")
        #expect(g.flags(code: other.code, flags: key.flags.union(other.flags), time: 1.5) == .holdCancel, "\(key)")
        #expect(release(&g, key, 1.6) == nil)
    }
}

@Test(arguments: [false, true])
func combinations_leave_modifier_taps_and_the_chord_alone(commandsEnabled: Bool) {
    var g = GestureMachine(shortcut: Shortcut(parsing: "press:control+option+key49")!, commandsEnabled: commandsEnabled)
    for key in ModifierKey.allCases {
        let gestures = doubleTap(&g, key, 1.0).compactMap { $0 }
        #expect(gestures == (commandsEnabled && key == .rightOption ? [.single, .single] : []), "\(key)")
    }
    #expect(Shortcut(parsing: "hold:option+command+key2")!.allowsCommandChord)
    // The chord still works with a combination.
    #expect(chord(&g, at: 5.0) == [nil, nil, nil, commandsEnabled ? .commandChord : nil])
}

@Test func left_and_right_sides_are_told_apart_for_every_modifier() {
    for key in ModifierKey.allCases {
        for other in ModifierKey.allCases where other != key {
            // Only the other key is down: never this key.
            #expect(!key.isDown(other.flags), "\(key) saw \(other)")
        }
        #expect(key.isDown(key.flags))
        #expect(!key.others(key.flags), "\(key) alone is standalone")
    }
    // Both sides of one kind: each sees the other as another modifier.
    let both = ModifierKey.leftShift.flags.union(ModifierKey.rightShift.flags)
    #expect(ModifierKey.leftShift.others(both) && ModifierKey.rightShift.others(both))
    // Only the generic mask (a virtual keyboard): both sides count as down.
    #expect(ModifierKey.leftControl.isDown(.control) && ModifierKey.rightControl.isDown(.control))
}
