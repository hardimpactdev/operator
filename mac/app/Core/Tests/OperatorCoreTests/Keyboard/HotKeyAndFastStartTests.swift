import Testing
@testable import OperatorCore

// Ported from hotkey.rs, escape.rs and activation.rs, same names.

private func binding(hold: Bool) -> HotKeyBinding {
    HotKeyBinding(combo: KeyCombo(parsing: "control+option+key49")!, hold: hold)
}

@Test func a_press_combination_toggles_once_per_press() {
    var down = false
    #expect(binding(hold: false).gesture(.pressed, down: &down) == .toggle)
    #expect(binding(hold: false).gesture(.pressed, down: &down) == nil, "key repeat")
    #expect(binding(hold: false).gesture(.released, down: &down) == nil)
    #expect(binding(hold: false).gesture(.pressed, down: &down) == .toggle)
}

@Test func a_hold_combination_starts_at_once_and_release_finishes() {
    var down = false
    #expect(binding(hold: true).gesture(.released, down: &down) == nil, "a release without a press")
    #expect(binding(hold: true).gesture(.pressed, down: &down) == .holdStart)
    #expect(binding(hold: true).gesture(.pressed, down: &down) == nil, "key repeat")
    #expect(binding(hold: true).gesture(.released, down: &down) == .holdEnd)
}

@Test func only_combinations_are_registered() {
    #expect(HotKeyBinding(Shortcut(parsing: "press:command+shift+key2")!)?.hold == false)
    #expect(HotKeyBinding(Shortcut(parsing: "hold:control+key2")!)?.hold == true)
    for name in ["double:fn", "hold:leftControl"] { #expect(HotKeyBinding(Shortcut(parsing: name)!) == nil) }
}

@Test func hot_key_ids_and_their_keys() {
    #expect(HotKeyID.allCases.map(\.rawValue) == [1, 2, 3, 4])
    #expect(HotKeyID.escape.keyCode == 53 && HotKeyID.escape.pressGesture == .cancel)
    #expect(HotKeyID.returnKey.keyCode == 36 && HotKeyID.returnKey.pressGesture == .submit)
    #expect(HotKeyID.keypadEnter.keyCode == 76 && HotKeyID.keypadEnter.pressGesture == .submit)
    #expect(HotKeyID.combination.keyCode == nil && HotKeyID.combination.pressGesture == nil)
    #expect(HotKeyError.message(code: -9878) == "macOS or another app already uses this shortcut")
    #expect(HotKeyError.message(code: -9879) == "macOS does not accept this shortcut")
    #expect(HotKeyError.message(code: -50) == "macOS refused this shortcut (error -50)")
}

@Test func reserve_escape_only_during_capture() {
    for state in ["arming", "recording"] { #expect(KeyReservation.captures(status: state)) }
    for state in ["idle", "ready", "loading", "transcribing", "importing", "error"] {
        #expect(!KeyReservation.captures(status: state))
    }
    #expect(KeyReservation(status: "recording", commandActive: false) == KeyReservation(escape: true, submit: true))
    // Command work keeps Escape, never Return.
    #expect(KeyReservation(status: "transcribing", commandActive: true) == KeyReservation(escape: true, submit: false))
    #expect(KeyReservation(status: "idle", commandActive: false) == .none)
    // A caller session's caller owns Escape and Return.
    #expect(KeyReservation(status: "recording", commandActive: false, callerSession: true) == .none)
    #expect(KeyReservation(status: "arming", commandActive: false, callerSession: true) == .none)
}

// MARK: activation.rs

private func snapshot() -> ActivationSnapshot {
    ActivationSnapshot(armable: true, voiceCommands: true, sounds: false, microphone: "mic-1", screenContext: true,
                       pauseTranscription: true)
}

@Test func double_tap_records_with_the_published_settings() {
    var gate = FastStartGate(snapshot: snapshot())
    let record = gate.plan(.double, at: 12.5, requestID: "id-1")!
    #expect(record.requestID == "id-1")
    #expect(record.gestureAt == 12.5)
    #expect(!record.command)
    #expect(!record.sounds)
    #expect(record.microphone == "mic-1")
    #expect(record.screenContext)
    #expect(record.pauseTranscription)
}

@Test func command_mode_never_uses_pause_transcription() {
    var gate = FastStartGate(snapshot: snapshot())
    let record = gate.plan(.commandChord, at: 1.0, requestID: "id")!
    #expect(record.command)
    #expect(!record.pauseTranscription)
}

@Test func only_one_start_until_react_publishes_again() {
    var gate = FastStartGate(snapshot: snapshot())
    #expect(gate.plan(.double, at: 1.0, requestID: "a") != nil)
    #expect(gate.plan(.double, at: 2.0, requestID: "b") == nil)
    gate.snapshot = snapshot()
    #expect(gate.plan(.double, at: 3.0, requestID: "c") != nil)
}

@Test func a_hold_records_like_a_double_tap() {
    var gate = FastStartGate(snapshot: snapshot())
    let record = gate.plan(.holdStart, at: 3.0, requestID: "id-hold")!
    #expect(record.requestID == "id-hold")
    #expect(record.pauseTranscription)
    for gesture in [KeyboardGesture.holdEnd, .holdCancel] {
        var fresh = FastStartGate(snapshot: snapshot())
        #expect(fresh.plan(gesture, at: 1.0, requestID: "id") == nil)
    }
}

@Test func a_key_combination_starts_like_a_double_tap_and_react_finishes() {
    var gate = FastStartGate(snapshot: snapshot())
    let record = gate.plan(.toggle, at: 4.0, requestID: "id-toggle")!
    #expect(record.requestID == "id-toggle")
    #expect(record.pauseTranscription)
    // While recording the snapshot is not armable: the toggle goes to the coordinator, which finishes.
    var busy = snapshot()
    busy.armable = false
    var busyGate = FastStartGate(snapshot: busy)
    #expect(busyGate.plan(.toggle, at: 5.0, requestID: "id") == nil)
}

@Test func leaves_other_gestures_and_busy_states_to_react() {
    for gesture in [KeyboardGesture.single, .cancel, .submit] {
        var gate = FastStartGate(snapshot: snapshot())
        #expect(gate.plan(gesture, at: 1.0, requestID: "id") == nil)
    }
    var busy = snapshot()
    busy.armable = false
    var gate = FastStartGate(snapshot: busy)
    #expect(gate.plan(.double, at: 1.0, requestID: "id") == nil)
    var noCommands = snapshot()
    noCommands.voiceCommands = false
    gate = FastStartGate(snapshot: noCommands)
    #expect(gate.plan(.commandChord, at: 1.0, requestID: "id") == nil)
    #expect(gate.plan(.double, at: 1.0, requestID: "id") != nil)
    // Nothing published yet: the coordinator decides.
    gate = FastStartGate()
    #expect(gate.plan(.double, at: 1.0, requestID: "id") == nil)
}

@Test func request_ids_count_up() {
    var gate = FastStartGate(snapshot: snapshot())
    #expect(gate.begin(.double, at: 1_700_000_000_123.4)?.requestID == "hotkey-1700000000123-0")
    gate.snapshot = snapshot()
    #expect(gate.begin(.toggle, at: 5)?.requestID == "hotkey-5-1")
    #expect(gate.begin(.single, at: 6) == nil)
    gate.snapshot = snapshot()
    #expect(gate.begin(.holdStart, at: 7)?.requestID == "hotkey-7-3", "every gesture takes a number")
}
