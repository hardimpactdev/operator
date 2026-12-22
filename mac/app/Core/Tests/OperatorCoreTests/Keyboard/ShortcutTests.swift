import Testing
@testable import OperatorCore

// Ported from keyboard.rs (names, parsing, conflicts) and its `capture` module, same names.

private func parsed(_ name: String) -> Shortcut { Shortcut(parsing: name)! }

@Test func names_parse() {
    let cases: [(String, Shortcut)] = [
        ("rightOption", .double(.rightOption)), ("leftOption", .double(.leftOption)),
        ("rightCommand", .double(.rightCommand)), ("fn", .double(.fn)), ("holdRightOption", .hold(.rightOption)),
        ("holdLeftOption", .hold(.leftOption)), ("holdFn", .hold(.fn)),
    ]
    for (name, shortcut) in cases {
        #expect(Shortcut(parsing: name) == shortcut)
        // Old names are stored again in the new form, which parses to the same shortcut.
        #expect(Shortcut(parsing: shortcut.name) == shortcut)
    }
    #expect(parsed("rightOption").name == "double:rightOption")
    #expect(parsed("holdFn").name == "hold:fn")
    #expect(Shortcut.default == .double(.rightOption))
}

@Test func every_modifier_parses_for_double_and_hold() {
    for key in ModifierKey.allCases {
        #expect(Shortcut(parsing: "double:\(key.name)") == .double(key))
        #expect(Shortcut(parsing: "hold:\(key.name)") == .hold(key))
    }
    #expect(Shortcut(parsing: "hold:leftControl") == .hold(.leftControl))
    #expect(Shortcut(parsing: "double:rightShift") == .double(.rightShift))
}

@Test func combinations_parse_and_print_canonically() {
    let space = KeyCombo(modifiers: [.control, .option], code: 49)!
    #expect(Shortcut(parsing: "press:control+option+key49") == .press(space))
    #expect(Shortcut(parsing: "press:option+control+key49") == .press(space), "any order")
    #expect(parsed("press:option+control+key49").name == "press:control+option+key49")
    #expect(Shortcut(parsing: "hold:option+key2") == .holdCombo(KeyCombo(modifiers: .option, code: 2)!))
    #expect(Shortcut(parsing: "press:key96") == .press(KeyCombo(modifiers: [], code: 96)!))
    #expect(Shortcut(parsing: "hold:key0") == .holdCombo(KeyCombo(modifiers: [], code: 0)!))
    #expect(parsed("press:command+shift+option+control+key12").name == "press:control+option+shift+command+key12")
    #expect(KeyCombo(parsing: "control+option+shift+command+key12")!.modifiers.carbon == 0x1b00)
    #expect(KeyCombo(parsing: "command+key49")!.modifiers.carbon == 0x100)
}

@Test func invalid_names_are_refused() {
    for name in ["", "off", "Off", "holdRightCommand", "double:", "double:option", "double:key49", "hold:", "hold:control",
                 "press:", "press:control", "press:control+", "press:control+key", "press:control+keyx",
                 "press:control+key049", "press:control+key-1", "press:control+key128", "press:control+key58",
                 "press:control+key57", "press:control+control+key1", "press:fn+key1", "press:leftOption+key1",
                 "press:control+key1+option", "press:rightOption", "triple:fn", "double:fn:x"] {
        #expect(Shortcut(parsing: name) == nil, "\(name)")
    }
}

/// Rust tested Operator and Operator Dev apart. One product now: right ⌥ is the dictation key and half
/// of the chord, so only holding a chord key is refused. ⌥ or ⌥⇧ alone is refused too (macOS 15+
/// does not register it; Rust left that to Carbon's error).
@Test func conflicts_per_product() {
    func refused(_ name: String) -> String? { parsed(name).conflict }
    for name in ["double:rightOption", "rightOption", "double:rightCommand", "double:leftOption",
                 "hold:leftOption", "double:fn", "hold:fn", "hold:leftCommand", "double:rightControl", "hold:rightShift",
                 "press:control+option+key49", "press:key96", "hold:key122", "press:shift+key96",
                 "press:command+shift+key9", "press:option+command+key9", "press:command+key49", "press:option+key96"] {
        #expect(refused(name) == nil, "\(name)")
    }
    #expect(refused("hold:rightOption") == "Holding right ⌥ would block the command chord")
    #expect(refused("holdRightOption") == "Holding right ⌥ would block the command chord")
    #expect(refused("hold:rightCommand") == "Holding right ⌘ would block the command chord")
    #expect(refused("press:key49") == "Add a modifier such as ⌃, ⌥ or ⌘")
    #expect(refused("hold:key0") == "Add a modifier such as ⌃, ⌥ or ⌘")
    #expect(refused("press:shift+key0") == "Shift alone would block typing. Add ⌃, ⌥ or ⌘")
    #expect(refused("press:command+key9") == "Operator pastes with ⌘V")
    #expect(refused("hold:command+key8") == "Every app uses this shortcut")
    #expect(refused("press:command+key48") == "Every app uses this shortcut")
    for code in [0, 6, 7, 8, 12, 13] { #expect(refused("press:command+key\(code)") == "Every app uses this shortcut") }
    #expect(refused("hold:option+key2") == "macOS does not accept ⌥ or ⌥⇧ alone. Add ⌃ or ⌘")
    #expect(refused("press:option+shift+key2") == "macOS does not accept ⌥ or ⌥⇧ alone. Add ⌃ or ⌘")
}

@Test func set_shortcut_refuses_conflicts_before_registering() {
    // `Shortcut.setting` and the recorder check `conflict` first; a refused shortcut never reaches Carbon.
    #expect(parsed("hold:rightCommand").conflict == "Holding right ⌘ would block the command chord")
    #expect(HotKeyBinding(parsed("hold:rightCommand")) == nil)
    #expect(Shortcut.setting("hold:rightCommand") == .default)
    #expect(Shortcut.setting("press:command+key9") == .default)
    #expect(Shortcut.setting("nonsense") == .default)
    #expect(Shortcut.setting("off") == .default)
    #expect(Shortcut.setting(nil) == .double(.rightOption))
    #expect(Shortcut.setting("holdFn") == .hold(.fn))
}

@Test func labels_follow_the_us_layout() {
    #expect(parsed("double:rightOption").keysLabel == "right ⌥")
    #expect(parsed("hold:fn").keysLabel == "fn")
    #expect(parsed("press:option+control+key49").keysLabel == "⌃⌥Space")
    #expect(parsed("press:control+option+shift+command+key0").keysLabel == "⌃⌥⇧⌘A")
    #expect(parsed("press:key96").keysLabel == "F5")
    #expect(parsed("press:control+key93").keysLabel == "⌃Key 93")
    #expect(parsed("double:rightOption").parts == ("Double-tap", "right ⌥", "Tap once more to finish."))
    #expect(parsed("hold:leftCommand").parts == ("Hold", "left ⌘", "Release it to finish."))
    #expect(parsed("press:key122").parts == ("Press", "F1", "Press it again to finish."))
}

@Test func a_recording_keeps_hold_to_talk_unless_holding_is_refused() {
    let held = Shortcut.hold(.fn)
    #expect(parsed("double:leftOption").recorded(keepingModeOf: held) == .hold(.leftOption))
    #expect(parsed("press:control+key49").recorded(keepingModeOf: held) == parsed("hold:control+key49"))
    // Holding right ⌘ or right ⌥ would block the chord: the recording stays a double tap.
    #expect(parsed("double:rightCommand").recorded(keepingModeOf: held) == .double(.rightCommand))
    #expect(parsed("double:rightOption").recorded(keepingModeOf: held) == .double(.rightOption))
    #expect(parsed("double:leftOption").recorded(keepingModeOf: .double(.fn)) == .double(.leftOption))
}

// MARK: The recorder (keyboard.rs `mod capture`)

private func tap(_ c: inout ShortcutRecorder, _ key: ModifierKey) -> RecordedShortcut? {
    #expect(c.flags(code: key.code, flags: key.flags) == nil)
    return c.flags(code: key.code, flags: [])
}

@Test func a_modifier_alone_records_its_double_tap() {
    for key in ModifierKey.allCases {
        var c = ShortcutRecorder()
        #expect(tap(&c, key) == .shortcut(.double(key)), "\(key)")
    }
    var c = ShortcutRecorder()
    #expect(tap(&c, .leftOption) == .shortcut(.double(.leftOption)))
    // Right ⌥ is Operator's dictation key: it records.
    c = ShortcutRecorder()
    #expect(tap(&c, .rightOption) == .shortcut(.double(.rightOption)))
    // Any duration: a long press is recorded the same way (no timing at all).
    c = ShortcutRecorder()
    #expect(c.flags(code: 55, flags: ModifierKey.leftCommand.flags) == nil)
    #expect(c.flags(code: 55, flags: []) == .shortcut(.double(.leftCommand)))
}

@Test func several_modifiers_without_a_key_are_refused() {
    var c = ShortcutRecorder()
    #expect(c.flags(code: 59, flags: ModifierKey.leftControl.flags) == nil)
    #expect(c.flags(code: 58, flags: ModifierKey.leftControl.flags.union(ModifierKey.leftOption.flags)) == nil)
    #expect(c.flags(code: 59, flags: ModifierKey.leftOption.flags) == nil, "left Option is still down")
    #expect(c.flags(code: 58, flags: []) == .error("Use one modifier alone, or add a key"))
    // Left and right of one kind count as two.
    c = ShortcutRecorder()
    _ = c.flags(code: 56, flags: ModifierKey.leftShift.flags)
    _ = c.flags(code: 60, flags: ModifierKey.leftShift.flags.union(ModifierKey.rightShift.flags))
    _ = c.flags(code: 56, flags: ModifierKey.rightShift.flags)
    #expect(c.flags(code: 60, flags: []) == .error("Use one modifier alone, or add a key"))
}

@Test func a_modifier_held_before_recording_started_is_ignored() {
    var c = ShortcutRecorder()
    #expect(c.flags(code: 55, flags: []) == nil, "release of a key pressed before")
    #expect(tap(&c, .fn) == .shortcut(.double(.fn)))
}

@Test func modifiers_and_a_key_record_a_combination() {
    var c = ShortcutRecorder()
    _ = c.flags(code: 59, flags: ModifierKey.leftControl.flags)
    _ = c.flags(code: 61, flags: ModifierKey.leftControl.flags.union(ModifierKey.rightOption.flags))
    // Sides are not told apart; fn (arrow keys, F-keys) is ignored.
    let flags = ModifierKey.leftControl.flags.union(ModifierKey.rightOption.flags).union(.function)
    #expect(c.keyDown(code: 49, flags: flags) == .shortcut(parsed("press:control+option+key49")))
    var d = ShortcutRecorder()
    #expect(d.keyDown(code: 2, flags: [.command, .rightCommand]) == .shortcut(parsed("press:command+key2")))
    // ⌥ alone with a key: macOS will not register it (Rust recorded it and let Carbon refuse).
    d = ShortcutRecorder()
    #expect(d.keyDown(code: 2, flags: [.option, .rightOption]) == .error("macOS does not accept ⌥ or ⌥⇧ alone. Add ⌃ or ⌘"))
    d = ShortcutRecorder()
    #expect(d.keyDown(code: 53, flags: [.option, .control]) == .shortcut(parsed("press:control+option+key53")), "⌃⌥Escape")
}

@Test func a_key_alone_needs_a_modifier_unless_it_is_a_function_key() {
    var c = ShortcutRecorder()
    #expect(c.keyDown(code: 0, flags: []) == .error("Add a modifier such as ⌃, ⌥ or ⌘"))
    #expect(c.keyDown(code: 123, flags: .function) == .error("Add a modifier such as ⌃, ⌥ or ⌘"), "an arrow key")
    for code in KeyCombo.functionKeys {
        #expect(c.keyDown(code: Int(code), flags: .function) == .shortcut(parsed("press:key\(code)")))
    }
    #expect(c.keyDown(code: 0, flags: [.shift, .leftShift]) == .error("Shift alone would block typing. Add ⌃, ⌥ or ⌘"))
    #expect(c.keyDown(code: 9, flags: [.command, .leftCommand]) == .error("Operator pastes with ⌘V"))
    #expect(c.keyDown(code: 57, flags: .control) == .error("This key cannot be a shortcut"), "Caps Lock")
}

@Test func escape_alone_cancels() {
    var c = ShortcutRecorder()
    #expect(c.keyDown(code: 53, flags: []) == .cancelled)
}

@Test func recorded_shortcuts_parse_back() {
    var c = ShortcutRecorder()
    var d = ShortcutRecorder()
    for result in [tap(&c, .leftControl), d.keyDown(code: 49, flags: [.control, .option])] {
        guard case .shortcut(let shortcut) = result else { Issue.record("\(String(describing: result))"); continue }
        #expect(Shortcut(parsing: shortcut.name) == shortcut)
    }
}

@Test func the_recorder_refuses_the_command_chord() {
    for optionFirst in [true, false] {
        var c = ShortcutRecorder()
        let first: ModifierKey = optionFirst ? .rightOption : .rightCommand
        let second: ModifierKey = optionFirst ? .rightCommand : .rightOption
        _ = c.flags(code: first.code, flags: first.flags)
        _ = c.flags(code: second.code, flags: first.flags.union(second.flags))
        _ = c.flags(code: first.code, flags: second.flags)
        #expect(c.flags(code: second.code, flags: []) == .error("Right ⌥ + right ⌘ is the command chord"))
    }
}
