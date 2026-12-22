use core_foundation::{
    base::TCFType,
    boolean::CFBoolean,
    dictionary::CFDictionary,
    runloop::{kCFRunLoopCommonModes, kCFRunLoopDefaultMode, CFRunLoop},
    string::CFString,
};
use core_graphics::event::{
    CGEvent, CGEventFlags, CGEventTap, CGEventTapLocation, CGEventTapOptions, CGEventTapPlacement,
    CGEventType, CallbackResult, EventField,
};
use core_graphics::event_source::{CGEventSource, CGEventSourceStateID};
use serde_json::{json, Value};
use std::{
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};
use tauri::Emitter;
#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    static kAXTrustedCheckOptionPrompt: core_foundation::string::CFStringRef;
    fn AXIsProcessTrusted() -> bool;
    fn CGPreflightListenEventAccess() -> bool;
    fn AXIsProcessTrustedWithOptions(options: core_foundation::dictionary::CFDictionaryRef)
        -> bool;
}
#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn IsSecureEventInputEnabled() -> bool;
}
static ACTIVE: AtomicBool = AtomicBool::new(false);
/// The event-tap thread's run loop while its tap is installed, so a permission check made
/// elsewhere can wake it.
static TAP_LOOP: Mutex<Option<CFRunLoop>> = Mutex::new(None);
/// A healthy tap sleeps this long between permission checks. The tap's own disable event, and
/// any status() call that finds permission gone (window focus, GET /status), wake it sooner.
const HEALTHY_RECHECK: Duration = Duration::from_secs(30);
/// While permission is missing, how often to look for it again.
const MISSING_RECHECK: Duration = Duration::from_secs(2);
pub fn trusted() -> bool {
    unsafe { AXIsProcessTrusted() }
}
fn can_listen() -> bool {
    trusted() || unsafe { CGPreflightListenEventAccess() }
}
pub fn status() -> Value {
    let accessibility = trusted();
    let input_monitoring = unsafe { CGPreflightListenEventAccess() };
    if ACTIVE.load(Ordering::Relaxed) && !accessibility && !input_monitoring {
        // Permission was revoked: let the tap thread notice now rather than at its next check.
        if let Some(runloop) = TAP_LOOP.lock().ok().as_deref().and_then(Option::as_ref) {
            runloop.stop();
        }
    }
    json!({"type":"keyboardPermissions","engine":"native","accessibility":accessibility,"inputMonitoring":input_monitoring,"hotkey":ACTIVE.load(Ordering::Relaxed),"secureInput":unsafe { IsSecureEventInputEnabled() },"escapeShortcut":crate::escape::status(),"shortcutHotkey":crate::hotkey::status()})
}
pub fn request() {
    let options = CFDictionary::from_CFType_pairs(&[(
        unsafe { CFString::wrap_under_get_rule(kAXTrustedCheckOptionPrompt) }.as_CFType(),
        CFBoolean::true_value().as_CFType(),
    )]);
    unsafe {
        AXIsProcessTrustedWithOptions(options.as_concrete_TypeRef());
    }
}
/// A modifier key that can start dictation alone (Settings → General → Dictation shortcut).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Key {
    LeftControl,
    RightControl,
    LeftShift,
    RightShift,
    LeftOption,
    RightOption,
    LeftCommand,
    RightCommand,
    /// Fn, or the Globe key.
    Fn,
}
// CGEventFlags: device-dependent bits for each side, then the generic masks.
const LEFT_CONTROL: u64 = 0x01;
const LEFT_SHIFT: u64 = 0x02;
const RIGHT_SHIFT: u64 = 0x04;
const LEFT_COMMAND: u64 = 0x08;
const RIGHT_COMMAND: u64 = 0x10;
const LEFT_OPTION: u64 = 0x20;
const RIGHT_OPTION: u64 = 0x40;
const RIGHT_CONTROL: u64 = 0x2000;
const SHIFT: u64 = 0x20000;
const CONTROL: u64 = 0x40000;
const OPTION: u64 = 0x80000;
const COMMAND: u64 = 0x100000;
const FUNCTION: u64 = 0x800000;
const SIDES: u64 = LEFT_CONTROL | RIGHT_CONTROL | LEFT_SHIFT | RIGHT_SHIFT | LEFT_OPTION | RIGHT_OPTION | LEFT_COMMAND | RIGHT_COMMAND;
const GENERIC: u64 = SHIFT | CONTROL | OPTION | COMMAND | FUNCTION;
impl Key {
    pub const ALL: [Key; 9] = [Key::LeftControl, Key::RightControl, Key::LeftShift, Key::RightShift, Key::LeftOption,
        Key::RightOption, Key::LeftCommand, Key::RightCommand, Key::Fn];
    fn code(self) -> i64 {
        match self {
            Key::LeftControl => 59, Key::RightControl => 62, Key::LeftShift => 56, Key::RightShift => 60, Key::LeftOption => 58,
            Key::RightOption => 61, Key::LeftCommand => 55, Key::RightCommand => 54, Key::Fn => 63,
        }
    }
    fn from_code(code: i64) -> Option<Key> { Key::ALL.into_iter().find(|key| key.code() == code) }
    /// The name in `double:<name>` and `hold:<name>`.
    pub fn name(self) -> &'static str {
        match self {
            Key::LeftControl => "leftControl", Key::RightControl => "rightControl", Key::LeftShift => "leftShift",
            Key::RightShift => "rightShift", Key::LeftOption => "leftOption", Key::RightOption => "rightOption",
            Key::LeftCommand => "leftCommand", Key::RightCommand => "rightCommand", Key::Fn => "fn",
        }
    }
    fn from_name(name: &str) -> Option<Key> { Key::ALL.into_iter().find(|key| key.name() == name) }
    /// This key's device bit (Fn has only its mask), the generic mask of its kind, and the
    /// other side's device bit.
    fn bits(self) -> (u64, u64, u64) {
        match self {
            Key::LeftControl => (LEFT_CONTROL, CONTROL, RIGHT_CONTROL),
            Key::RightControl => (RIGHT_CONTROL, CONTROL, LEFT_CONTROL),
            Key::LeftShift => (LEFT_SHIFT, SHIFT, RIGHT_SHIFT),
            Key::RightShift => (RIGHT_SHIFT, SHIFT, LEFT_SHIFT),
            Key::LeftOption => (LEFT_OPTION, OPTION, RIGHT_OPTION),
            Key::RightOption => (RIGHT_OPTION, OPTION, LEFT_OPTION),
            Key::LeftCommand => (LEFT_COMMAND, COMMAND, RIGHT_COMMAND),
            Key::RightCommand => (RIGHT_COMMAND, COMMAND, LEFT_COMMAND),
            Key::Fn => (FUNCTION, FUNCTION, 0),
        }
    }
    /// Whether the key is down after a flags change. Without device bits (some virtual
    /// keyboards) the generic mask counts unless the other side's bit is set.
    fn down(self, bits: u64) -> bool {
        let (own, kind, other) = self.bits();
        bits & own != 0 || (bits & kind != 0 && bits & other == 0)
    }
    /// Any other modifier held: the press is not a standalone tap or hold.
    fn others(self, bits: u64) -> bool {
        let (own, kind, _) = self.bits();
        bits & ((SIDES & !own) | (GENERIC & !kind)) != 0
    }
}

/// A key combination for `press:` and `hold:`: generic modifiers (sides are not told apart)
/// plus one key code. Registered with Carbon (hotkey.rs).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Combo {
    /// MOD_CONTROL | MOD_OPTION | MOD_SHIFT | MOD_COMMAND.
    pub modifiers: u8,
    pub code: u16,
}
const MOD_CONTROL: u8 = 1;
const MOD_OPTION: u8 = 2;
const MOD_SHIFT: u8 = 4;
const MOD_COMMAND: u8 = 8;
/// Names in the order macOS shows them (⌃⌥⇧⌘), which is also the stored order.
const MODIFIER_NAMES: [(u8, &str); 4] = [(MOD_CONTROL, "control"), (MOD_OPTION, "option"), (MOD_SHIFT, "shift"), (MOD_COMMAND, "command")];
/// Key codes of F1–F20, which may be a shortcut without a modifier.
const FUNCTION_KEYS: [u16; 20] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90];
impl Combo {
    /// Any key except the modifiers themselves and Caps Lock (54–63).
    fn new(modifiers: u8, code: i64) -> Option<Combo> {
        (modifiers < 16 && (0..128).contains(&code) && !(54..=63).contains(&code)).then_some(Combo { modifiers, code: code as u16 })
    }
    /// The generic modifiers held in an event's flags (fn is ignored: Carbon cannot use it).
    fn modifiers_of(bits: u64) -> u8 {
        [(CONTROL | LEFT_CONTROL | RIGHT_CONTROL, MOD_CONTROL), (OPTION | LEFT_OPTION | RIGHT_OPTION, MOD_OPTION),
            (SHIFT | LEFT_SHIFT | RIGHT_SHIFT, MOD_SHIFT), (COMMAND | LEFT_COMMAND | RIGHT_COMMAND, MOD_COMMAND)]
            .into_iter().filter(|(mask, _)| bits & mask != 0).fold(0, |all, (_, m)| all | m)
    }
    /// `control+option+key49`: modifiers in any order, each once, then `key<code>`.
    pub fn parse(text: &str) -> Option<Combo> {
        let mut parts: Vec<&str> = text.split('+').collect();
        let digits = parts.pop()?.strip_prefix("key")?;
        let code: i64 = digits.parse().ok()?;
        if digits != code.to_string() { return None; }
        let mut modifiers = 0;
        for part in parts {
            let (bit, _) = MODIFIER_NAMES.into_iter().find(|(_, name)| *name == part)?;
            if modifiers & bit != 0 { return None; }
            modifiers |= bit;
        }
        Combo::new(modifiers, code)
    }
    pub fn name(self) -> String {
        let mut parts: Vec<String> = MODIFIER_NAMES.into_iter().filter(|(bit, _)| self.modifiers & bit != 0).map(|(_, name)| name.to_string()).collect();
        parts.push(format!("key{}", self.code));
        parts.join("+")
    }
    fn function_key(self) -> bool { FUNCTION_KEYS.contains(&self.code) }
    /// Carbon's modifier mask: cmdKey, shiftKey, optionKey, controlKey.
    pub fn carbon_modifiers(self) -> u32 {
        [(MOD_COMMAND, 0x100), (MOD_SHIFT, 0x200), (MOD_OPTION, 0x800), (MOD_CONTROL, 0x1000)]
            .into_iter().filter(|(bit, _)| self.modifiers & bit != 0).fold(0, |all, (_, mask)| all | mask)
    }
    /// Why this combination cannot be the shortcut: Carbon consumes it in every app.
    fn conflict(self) -> Option<&'static str> {
        if self.function_key() { return None; }
        match (self.modifiers, self.code) {
            (0, _) => Some("Add a modifier such as ⌃, ⌥ or ⌘"),
            (MOD_SHIFT, _) => Some("Shift alone would block typing. Add ⌃, ⌥ or ⌘"),
            // Operator's paste sends ⌘V (keycode 9); a hot key would swallow it.
            (MOD_COMMAND, 9) => Some("Operator pastes with ⌘V"),
            // ⌘A, ⌘Z, ⌘X, ⌘C, ⌘Q, ⌘W (by key position) and ⌘Tab.
            (MOD_COMMAND, 0 | 6 | 7 | 8 | 12 | 13 | 48) => Some("Every app uses this shortcut"),
            _ => None,
        }
    }
}

/// The dictation shortcut, stored by React in `operator.shortcut`:
/// `off`; `double:<key>` (a double tap starts, a single tap finishes); `hold:<key>` (holding
/// starts after HOLD_DELAY, release finishes); `press:<combo>` (toggles); `hold:<combo>`
/// (records while held). See Key::name and Combo::parse.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Shortcut {
    Off,
    Double(Key),
    Hold(Key),
    Press(Combo),
    HoldCombo(Combo),
}
impl Shortcut {
    /// Operator: double-tap right Option.
    pub const DEFAULT: Shortcut = Shortcut::Double(Key::RightOption);
    /// Parses a stored value, including the names stored before shortcuts were recordable.
    pub fn parse(name: &str) -> Option<Shortcut> {
        let legacy = match name {
            "off" => Some(Shortcut::Off),
            "rightOption" => Some(Shortcut::Double(Key::RightOption)),
            "leftOption" => Some(Shortcut::Double(Key::LeftOption)),
            "rightCommand" => Some(Shortcut::Double(Key::RightCommand)),
            "fn" => Some(Shortcut::Double(Key::Fn)),
            "holdRightOption" => Some(Shortcut::Hold(Key::RightOption)),
            "holdLeftOption" => Some(Shortcut::Hold(Key::LeftOption)),
            "holdFn" => Some(Shortcut::Hold(Key::Fn)),
            _ => None,
        };
        if legacy.is_some() { return legacy; }
        match name.split_once(':')? {
            ("double", key) => Key::from_name(key).map(Shortcut::Double),
            ("hold", rest) => Key::from_name(rest).map(Shortcut::Hold).or_else(|| Combo::parse(rest).map(Shortcut::HoldCombo)),
            ("press", combo) => Combo::parse(combo).map(Shortcut::Press),
            _ => None,
        }
    }
    /// The stored form (canonical: modifiers in ⌃⌥⇧⌘ order).
    pub fn name(self) -> String {
        match self {
            Shortcut::Off => "off".into(),
            Shortcut::Double(key) => format!("double:{}", key.name()),
            Shortcut::Hold(key) => format!("hold:{}", key.name()),
            Shortcut::Press(combo) => format!("press:{}", combo.name()),
            Shortcut::HoldCombo(combo) => format!("hold:{}", combo.name()),
        }
    }
    /// The modifier key the event tap watches; combinations go through Carbon instead.
    fn key(self) -> Option<Key> {
        match self { Shortcut::Double(key) | Shortcut::Hold(key) => Some(key), _ => None }
    }
    /// The command chord (right Option + right Command, Operator) collides with holding either key.
    pub fn allows_command_chord(self) -> bool {
        !matches!(self, Shortcut::Hold(Key::RightOption | Key::RightCommand))
    }
    /// Why this shortcut cannot be used, as a short message for Settings; None when it can.
    pub fn conflict(self) -> Option<&'static str> {
        match self {
            Shortcut::Press(combo) | Shortcut::HoldCombo(combo) => combo.conflict(),
            _ => None,
        }
    }
}
/// How long a standalone press must last before a hold starts recording.
pub const HOLD_DELAY: f64 = 0.3;
static SHORTCUT: Mutex<Shortcut> = Mutex::new(Shortcut::DEFAULT);
/// Sets the dictation shortcut. Refuses unknown values, conflicts (`Shortcut::conflict`) and
/// combinations macOS will not register; the previous shortcut then stays.
#[tauri::command]
pub fn set_shortcut(app: tauri::AppHandle, shortcut: String) -> Result<(), String> {
    let shortcut = Shortcut::parse(&shortcut).ok_or("Unknown shortcut")?;
    if let Some(reason) = shortcut.conflict() { return Err(reason.into()); }
    crate::hotkey::apply(&app, shortcut)?;
    *SHORTCUT.lock().map_err(|e| e.to_string())? = shortcut;
    Ok(())
}

/// The shortcut recorder: what the user presses next (see `Capture`).
static CAPTURE: Mutex<Option<Capture>> = Mutex::new(None);
/// Starts or stops recording a shortcut. While it records, gestures start nothing; the next
/// modifier tap or key combination is sent as `shortcut-recorded`, which also ends it.
#[tauri::command]
pub fn record_shortcut(app: tauri::AppHandle, active: bool) {
    if let Ok(mut capture) = CAPTURE.lock() { *capture = active.then(Capture::default); }
    crate::hotkey::suspend(&app, active);
}
/// What a recording produced: `{shortcut}`, `{error}` or `{cancelled: true}`.
#[derive(Debug, PartialEq)]
pub enum Captured {
    Shortcut(String),
    Error(&'static str),
    Cancelled,
}
impl Captured {
    fn checked(shortcut: Shortcut) -> Captured {
        match shortcut.conflict() { Some(reason) => Captured::Error(reason), None => Captured::Shortcut(shortcut.name()) }
    }
    fn payload(&self) -> Value {
        match self {
            Captured::Shortcut(shortcut) => json!({"shortcut": shortcut}),
            Captured::Error(error) => json!({"error": error}),
            Captured::Cancelled => json!({"cancelled": true}),
        }
    }
}
/// The recorder's state machine, fed by the event tap. A modifier pressed and released alone
/// gives `double:<key>`; modifiers plus a key give `press:<combo>`.
#[derive(Default)]
pub struct Capture {
    /// Modifier keys pressed since all modifiers were last up.
    seen: Vec<Key>,
}
impl Capture {
    fn flags(&mut self, code: i64, bits: u64) -> Option<Captured> {
        if let Some(key) = Key::from_code(code).filter(|key| key.down(bits)) {
            if !self.seen.contains(&key) { self.seen.push(key); }
        }
        if bits & (SIDES | GENERIC) != 0 || self.seen.is_empty() { return None; }
        Some(match std::mem::take(&mut self.seen)[..] {
            [key] => Captured::checked(Shortcut::Double(key)),
            _ => Captured::Error("Use one modifier alone, or add a key"),
        })
    }
    fn key_down(&mut self, code: i64, bits: u64) -> Option<Captured> {
        let modifiers = Combo::modifiers_of(bits);
        if code == 53 && modifiers == 0 { return Some(Captured::Cancelled); }
        let Some(combo) = Combo::new(modifiers, code) else { return Some(Captured::Error("This key cannot be a shortcut")) };
        Some(Captured::checked(Shortcut::Press(combo)))
    }
}
/// Feeds the recorder when it is listening. Returns false when it is not.
fn capture(app: &tauri::AppHandle, kind: CGEventType, code: i64, bits: u64) -> bool {
    let Ok(mut current) = CAPTURE.lock() else { return false };
    let Some(capture) = current.as_mut() else { return false };
    let result = match kind {
        CGEventType::KeyDown => capture.key_down(code, bits),
        CGEventType::FlagsChanged => capture.flags(code, bits),
        _ => None,
    };
    if let Some(result) = result {
        *current = None;
        drop(current);
        crate::hotkey::suspend(app, false);
        let _ = app.emit("shortcut-recorded", result.payload());
    }
    true
}
fn shortcut() -> Shortcut {
    SHORTCUT.lock().map(|s| *s).unwrap_or(Shortcut::DEFAULT)
}

#[derive(Default)]
struct CommandChord {
    option: bool,
    command: bool,
    started: Option<f64>,
    blocked: bool,
}
impl CommandChord {
    fn cancel(&mut self) { self.blocked = true; self.started = None; }
    fn update(&mut self, option: bool, command: bool, other: bool, time: f64) -> bool {
        if !self.option && !self.command { self.blocked = false; }
        if other { self.cancel(); }
        if option && command && !(self.option && self.command) && self.started.is_none() && !self.blocked {
            self.started = Some(time);
        }
        self.option = option;
        self.command = command;
        if !option && !command {
            let triggered = !self.blocked && self.started.is_some_and(|start| time - start < 0.5);
            self.started = None;
            self.blocked = false;
            return triggered;
        }
        false
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Hold {
    None,
    /// A standalone press of this generation, not yet long enough.
    Pending(u64),
    Started,
}
struct Gesture {
    shortcut: Shortcut,
    down: bool,
    standalone: bool,
    pressed: f64,
    last: Option<f64>,
    hold: Hold,
    generation: u64,
    chord: CommandChord,
}
impl Default for Gesture {
    fn default() -> Self { Gesture::new(Shortcut::Double(Key::RightOption)) }
}
impl Gesture {
    fn new(shortcut: Shortcut) -> Self {
        Gesture { shortcut, down: false, standalone: false, pressed: 0.0, last: None, hold: Hold::None, generation: 0, chord: CommandChord::default() }
    }
    /// Another key or modifier: no tap or hold continues. A started hold is cancelled.
    fn other(&mut self) -> Option<&'static str> {
        self.standalone = false;
        self.last = None;
        let started = self.hold == Hold::Started;
        self.hold = Hold::None;
        started.then_some("holdCancel")
    }
    /// A flags change: the dictation gesture ("single", "double", "holdStart", "holdEnd",
    /// "holdCancel") or, in Operator, the command chord ("command").
    fn flags(&mut self, code: i64, bits: u64, time: f64) -> Option<&'static str> {
        let option = Key::RightOption.down(bits);
        let command = Key::RightCommand.down(bits);
        let chord_other = bits & (LEFT_COMMAND | LEFT_OPTION | SHIFT | CONTROL | FUNCTION) != 0;
        let key = self.shortcut.key();
        // The chord's keys never count as dictation taps of the other chord key.
        let partner = match key {
            Some(Key::RightOption) => command || self.chord.command,
            Some(Key::RightCommand) => option || self.chord.option,
            _ => false,
        };
        let suppress = partner || self.chord.started.is_some();
        let navigation = self.chord.update(option, command, chord_other, time);
        // Chord keys never count as standalone dictation taps.
        let chord = navigation && self.shortcut.allows_command_chord();
        let Some(key) = key else { return chord.then_some("command") };
        let mut event = None;
        if code != key.code() || suppress { event = self.other(); }
        if code == key.code() {
            let gesture = self.trigger(key.down(bits), key.others(bits) || partner, time);
            if !suppress { event = event.or(gesture); }
        }
        if chord { Some("command") } else { event }
    }
    fn trigger(&mut self, down: bool, other: bool, time: f64) -> Option<&'static str> {
        let previous = self.down;
        self.down = down;
        let hold = matches!(self.shortcut, Shortcut::Hold(_));
        if down && !previous {
            self.pressed = time;
            self.standalone = !other;
            if hold && self.standalone {
                self.generation += 1;
                self.hold = Hold::Pending(self.generation);
            }
            return None;
        }
        if !down && previous && self.hold == Hold::Started {
            self.hold = Hold::None;
            return Some("holdEnd");
        }
        if !down { self.hold = Hold::None; }
        if down || !previous || !self.standalone || time - self.pressed >= 0.5 {
            return None;
        }
        // In hold mode a short tap only finishes a recording (or shows a hint).
        if hold { return Some("single"); }
        let double = self.last.is_some_and(|last| time - last < 0.35);
        self.last = if double { None } else { Some(time) };
        Some(if double { "double" } else { "single" })
    }
    /// The hold timer: starts the recording when the press of `generation` is still held alone.
    fn hold_due(&mut self, generation: u64) -> Option<&'static str> {
        if self.hold != Hold::Pending(generation) || !self.down || !self.standalone { return None; }
        self.hold = Hold::Started;
        Some("holdStart")
    }
    fn pending_hold(&self) -> Option<u64> {
        match self.hold { Hold::Pending(generation) => Some(generation), _ => None }
    }
}
/// Starts a gesture's recording through the fast path and tells React.
pub(crate) fn emit_gesture(handle: &tauri::AppHandle, gesture: &str) {
    let at = crate::activation::now_ms();
    // A started recording's ID rides along; React adopts it.
    let request_id = crate::activation::begin(handle, gesture, at);
    let _ = handle.emit("worker", json!({"type":"gesture","engine":"native","gesture":gesture,"requestId":request_id,"at":at}));
}
pub fn start(app: tauri::AppHandle) {
    std::thread::spawn(move || loop {
        if !can_listen() {
            ACTIVE.store(false, Ordering::Relaxed);
            let _ = app.emit("worker", status());
            std::thread::sleep(MISSING_RECHECK);
            continue;
        }
        let gesture = Arc::new(Mutex::new(Gesture::new(shortcut())));
        let origin = Instant::now();
        let handle = app.clone();
        let disabled = Arc::new(AtomicBool::new(false));
        let flag = disabled.clone();
        let tap = CGEventTap::new(
            CGEventTapLocation::Session,
            CGEventTapPlacement::HeadInsertEventTap,
            CGEventTapOptions::ListenOnly,
            vec![CGEventType::KeyDown, CGEventType::FlagsChanged],
            move |_, kind, event| {
                if matches!(
                    kind,
                    CGEventType::TapDisabledByTimeout | CGEventType::TapDisabledByUserInput
                ) {
                    flag.store(true, Ordering::Relaxed);
                    CFRunLoop::get_current().stop();
                    return CallbackResult::Keep;
                }
                if let Ok(mut state) = gesture.lock() {
                    // Settings changed the shortcut: start over with it.
                    let current = shortcut();
                    if state.shortcut != current { *state = Gesture::new(current); }
                    // The recorder is listening: the keys start nothing.
                    if capture(&handle, kind, event.get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE), event.get_flags().bits()) {
                        *state = Gesture::new(current);
                        return CallbackResult::Keep;
                    }
                    if matches!(kind, CGEventType::KeyDown) {
                        if event.get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE) == 53 && !crate::escape::registered() {
                            let _ = handle.emit(
                                "worker",
                                json!({"type":"gesture","engine":"native","gesture":"escape"}),
                            );
                        }
                        state.chord.cancel();
                        // Return while it finishes a dictation (escape.rs "submit") is no other key:
                        // it must not cancel a held shortcut.
                        let code = event.get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE);
                        let submit = matches!(code, 36 | 76) && crate::escape::submit_registered();
                        if !submit { if let Some(gesture) = state.other() { emit_gesture(&handle, gesture); } }
                    }
                    if matches!(kind, CGEventType::FlagsChanged) {
                        let code = event.get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE);
                        if let Some(gesture) = state.flags(code, event.get_flags().bits(), origin.elapsed().as_secs_f64()) {
                            emit_gesture(&handle, gesture);
                        }
                        // A hold starts once the key stays down alone for HOLD_DELAY.
                        if let Some(generation) = state.pending_hold() {
                            let (gesture, handle) = (gesture.clone(), handle.clone());
                            std::thread::spawn(move || {
                                std::thread::sleep(Duration::from_secs_f64(HOLD_DELAY));
                                let due = gesture.lock().ok().and_then(|mut g| g.hold_due(generation));
                                if let Some(started) = due { emit_gesture(&handle, started); }
                            });
                        }
                    }
                }
                CallbackResult::Keep
            },
        );
        if let Ok(tap) = tap {
            if let Ok(source) = tap.mach_port().create_runloop_source(0) {
                let runloop = CFRunLoop::get_current();
                runloop.add_source(&source, unsafe { kCFRunLoopCommonModes });
                tap.enable();
                ACTIVE.store(true, Ordering::Relaxed);
                let _ = app.emit("worker", status());
                if let Ok(mut current) = TAP_LOOP.lock() {
                    *current = Some(runloop.clone());
                }
                // Events are handled inside the run loop; it returns only to recheck.
                while can_listen() && !disabled.load(Ordering::Relaxed) {
                    CFRunLoop::run_in_mode(
                        unsafe { kCFRunLoopDefaultMode },
                        HEALTHY_RECHECK,
                        false,
                    );
                }
                if let Ok(mut current) = TAP_LOOP.lock() {
                    *current = None;
                }
                runloop.remove_source(&source, unsafe { kCFRunLoopCommonModes });
            }
        }
        ACTIVE.store(false, Ordering::Relaxed);
        let _ = app.emit("worker", status());
        std::thread::sleep(Duration::from_secs(1));
    });
}
/// Return, for a dictation finished with Return ("submit"): sent after the paste landed.
pub fn return_key() -> Result<(), String> {
    if !trusted() { return Err("Accessibility is needed to press Return.".into()); }
    let source = CGEventSource::new(CGEventSourceStateID::HIDSystemState).map_err(|_| "Unable to create keyboard event source")?;
    for down in [true, false] {
        let event = CGEvent::new_keyboard_event(source.clone(), 36, down).map_err(|_| "Unable to create the Return key")?;
        event.set_flags(CGEventFlags::CGEventFlagNull);
        event.post(CGEventTapLocation::HID);
    }
    Ok(())
}
pub fn paste_key() -> Result<(), String> {
    if !trusted() {
        return Err(format!(
            "Enable {} in System Settings → Privacy & Security → Accessibility to paste.",
            crate::PRODUCT
        ));
    }
    let source = CGEventSource::new(CGEventSourceStateID::HIDSystemState)
        .map_err(|_| "Unable to create keyboard event source")?;
    let down = CGEvent::new_keyboard_event(source.clone(), 9, true)
        .map_err(|_| "Unable to create paste key")?;
    let up =
        CGEvent::new_keyboard_event(source, 9, false).map_err(|_| "Unable to create paste key")?;
    down.set_flags(CGEventFlags::CGEventFlagCommand);
    up.set_flags(CGEventFlags::CGEventFlagCommand);
    down.post(CGEventTapLocation::HID);
    up.post(CGEventTapLocation::HID);
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    fn tap(g: &mut Gesture, t: f64) -> Option<&'static str> {
        assert_eq!(g.trigger(true, false, t), None);
        g.trigger(false, false, t + 0.05)
    }

    #[test]
    fn right_modifier_chord_in_either_order_emits_once_after_release() {
        const OPTION: u64 = 0x80040;
        const COMMAND: u64 = 0x100010;
        for option_first in [true, false] {
            for option_released_first in [true, false] {
                let mut g = Gesture::default();
                assert_eq!(g.flags(if option_first {61} else {54}, if option_first {OPTION} else {COMMAND}, 1.0), None);
                assert_eq!(g.flags(if option_first {54} else {61}, OPTION | COMMAND, 1.05), None);
                assert_eq!(g.flags(if option_released_first {61} else {54}, if option_released_first {COMMAND} else {OPTION}, 1.1), None);
                assert_eq!(g.flags(if option_released_first {54} else {61}, 0, 1.15), Some("command"));
                assert_eq!(g.flags(61, OPTION, 1.2), None);
                assert_eq!(g.flags(61, 0, 1.25), Some("single"));
            }
        }
    }
    #[test]
    fn command_chord_rejects_typing_extra_modifiers_and_holds() {
        for mode in 0..3 {
            let mut g = Gesture::default();
            g.flags(61, 0x80040, 1.0);
            g.flags(54, 0x180050, 1.05);
            if mode == 0 { g.chord.cancel(); g.other(); } // another key was typed
            if mode == 1 { g.flags(56, 0x1a0050, 1.08); g.flags(56, 0x180050, 1.09); }
            let end = if mode == 2 {2.0} else {1.2};
            assert_eq!(g.flags(54, 0x80040, end), None);
            assert_eq!(g.flags(61, 0, end + 0.01), None);
        }
    }
    #[test]
    fn left_modifiers_never_activate_command_mode() {
        let mut g = Gesture::default();
        assert_eq!(g.flags(61, 0x80040, 1.0), None);
        assert_eq!(g.flags(55, 0x180048, 1.05), None);
        assert_eq!(g.flags(55, 0x80040, 1.1), None);
        assert_eq!(g.flags(61, 0, 1.15), None);
        assert_eq!(g.flags(58, 0x80020, 2.0), None);
        assert_eq!(g.flags(54, 0x180030, 2.05), None);
        assert_eq!(g.flags(54, 0x80020, 2.1), None);
        assert_eq!(g.flags(58, 0, 2.15), None);
    }
    #[test]
    fn complete_taps() {
        let mut g = Gesture::default();
        assert_eq!(tap(&mut g, 1.0), Some("single"));
        assert_eq!(tap(&mut g, 1.2), Some("double"));
        assert_eq!(tap(&mut g, 3.0), Some("single"));
    }
    #[test]
    fn ignore_chords_and_holds() {
        let mut g = Gesture::default();
        g.trigger(true, false, 1.0);
        g.other();
        assert_eq!(g.trigger(false, false, 1.1), None);
        g.trigger(true, true, 2.0);
        assert_eq!(g.trigger(false, false, 2.1), None);
        g.trigger(true, false, 3.0);
        assert_eq!(g.trigger(false, false, 3.7), None);
    }
    #[test]
    fn slow_taps_do_not_start() {
        let mut g = Gesture::default();
        assert_eq!(tap(&mut g, 1.0), Some("single"));
        assert_eq!(tap(&mut g, 1.7), Some("single"));
    }

    // Flags for one key down: device bit plus generic mask.
    fn bits(key: Key) -> u64 { let (own, kind, _) = key.bits(); own | kind }
    fn press(g: &mut Gesture, key: Key, t: f64) -> Option<&'static str> { g.flags(key.code(), bits(key), t) }
    fn release(g: &mut Gesture, key: Key, t: f64) -> Option<&'static str> { g.flags(key.code(), 0, t) }
    fn double_tap(g: &mut Gesture, key: Key, t: f64) -> Vec<Option<&'static str>> {
        vec![press(g, key, t), release(g, key, t + 0.05), press(g, key, t + 0.15), release(g, key, t + 0.2)]
    }
    #[test]
    fn every_double_tap_shortcut_starts_on_its_own_key_only() {
        let keys = Key::ALL;
        for key in keys {
            let mut g = Gesture::new(Shortcut::Double(key));
            assert_eq!(double_tap(&mut g, key, 1.0), vec![None, Some("single"), None, Some("double")], "{key:?}");
            for other in keys.into_iter().filter(|k| *k != key) {
                assert!(double_tap(&mut g, other, 3.0).iter().all(Option::is_none), "{key:?} reacted to {other:?}");
            }
        }
    }
    #[test]
    fn a_tap_with_another_modifier_held_is_no_tap() {
        let mut g = Gesture::new(Shortcut::Double(Key::LeftOption));
        // Shift held while left Option is tapped (typing a character).
        assert_eq!(g.flags(56, 0x20002, 1.0), None);
        assert_eq!(g.flags(58, 0xa0022, 1.05), None);
        assert_eq!(g.flags(58, 0x20002, 1.1), None);
        // Fn held (arrow keys) while Fn is the shortcut's partner: right Command tap with Fn down.
        let mut g = Gesture::new(Shortcut::Double(Key::RightCommand));
        assert_eq!(g.flags(63, 0x800000, 2.0), None);
        assert_eq!(g.flags(54, 0x900010, 2.05), None);
        assert_eq!(g.flags(54, 0x800000, 2.1), None);
        // Left and right Option are told apart by their device bits.
        let mut g = Gesture::new(Shortcut::Double(Key::RightOption));
        assert!(double_tap(&mut g, Key::LeftOption, 3.0).iter().all(Option::is_none));
    }
    #[test]
    fn off_never_starts_dictation() {
        let mut g = Gesture::new(Shortcut::Off);
        for key in Key::ALL {
            assert!(double_tap(&mut g, key, 1.0).iter().all(Option::is_none));
        }
    }
    #[test]
    fn a_hold_starts_after_the_delay_and_release_finishes() {
        for key in Key::ALL {
            let mut g = Gesture::new(Shortcut::Hold(key));
            assert_eq!(press(&mut g, key, 1.0), None);
            let generation = g.pending_hold().unwrap();
            assert_eq!(g.hold_due(generation), Some("holdStart"));
            assert_eq!(g.hold_due(generation), None, "starts once");
            assert_eq!(release(&mut g, key, 4.0), Some("holdEnd"), "{key:?}: a long hold still ends");
            assert_eq!(g.pending_hold(), None);
        }
    }
    #[test]
    fn a_short_press_in_hold_mode_is_a_tap_not_a_hold() {
        let mut g = Gesture::new(Shortcut::Hold(Key::RightOption));
        assert_eq!(press(&mut g, Key::RightOption, 1.0), None);
        let generation = g.pending_hold().unwrap();
        assert_eq!(release(&mut g, Key::RightOption, 1.1), Some("single"));
        assert_eq!(g.hold_due(generation), None, "the timer of a released press does nothing");
        // A later press has its own generation; the old timer cannot start it.
        assert_eq!(press(&mut g, Key::RightOption, 2.0), None);
        assert_eq!(g.hold_due(generation), None);
        assert_eq!(g.hold_due(g.pending_hold().unwrap()), Some("holdStart"));
    }
    #[test]
    fn another_key_stops_a_hold() {
        // Before the delay: no recording.
        let mut g = Gesture::new(Shortcut::Hold(Key::LeftOption));
        press(&mut g, Key::LeftOption, 1.0);
        let generation = g.pending_hold().unwrap();
        assert_eq!(g.other(), None);
        assert_eq!(g.hold_due(generation), None);
        assert_eq!(release(&mut g, Key::LeftOption, 1.5), None);
        // After it: the recording is cancelled, and the release does not finish it.
        press(&mut g, Key::LeftOption, 2.0);
        assert_eq!(g.hold_due(g.pending_hold().unwrap()), Some("holdStart"));
        assert_eq!(g.flags(56, 0xa0022, 2.5), Some("holdCancel"));
        assert_eq!(release(&mut g, Key::LeftOption, 2.6), None);
        // A modifier held from the start: never a hold.
        let mut g = Gesture::new(Shortcut::Hold(Key::Fn));
        assert_eq!(g.flags(63, 0x820000, 3.0), None);
        assert_eq!(g.pending_hold(), None);
    }
    #[test]
    fn the_command_chord_is_offered_only_without_a_colliding_hold() {
        assert!(Shortcut::Double(Key::RightOption).allows_command_chord());
        assert!(Shortcut::Double(Key::RightCommand).allows_command_chord());
        assert!(Shortcut::Hold(Key::Fn).allows_command_chord());
        assert!(Shortcut::Off.allows_command_chord());
        assert!(!Shortcut::Hold(Key::RightOption).allows_command_chord());
        assert!(!Shortcut::Hold(Key::RightCommand).allows_command_chord());
    }
    #[test]
    fn the_chord_never_taps_a_right_command_shortcut() {
        let mut g = Gesture::new(Shortcut::Double(Key::RightCommand));
        g.flags(61, 0x80040, 1.0);
        assert_eq!(g.flags(54, 0x180050, 1.05), None);
        assert_eq!(g.flags(54, 0x80040, 1.1), None);
        let chord = g.flags(61, 0, 1.15);
        assert_eq!(chord, Some("command"));
        assert!(double_tap(&mut g, Key::RightCommand, 2.0).ends_with(&[Some("double")]));
    }
    #[test]
    fn names_parse() {
        for (name, shortcut) in [("off", Shortcut::Off), ("rightOption", Shortcut::Double(Key::RightOption)), ("leftOption", Shortcut::Double(Key::LeftOption)),
            ("rightCommand", Shortcut::Double(Key::RightCommand)), ("fn", Shortcut::Double(Key::Fn)), ("holdRightOption", Shortcut::Hold(Key::RightOption)),
            ("holdLeftOption", Shortcut::Hold(Key::LeftOption)), ("holdFn", Shortcut::Hold(Key::Fn))] {
            assert_eq!(Shortcut::parse(name), Some(shortcut));
            // Old names are stored again in the new form, which parses to the same shortcut.
            assert_eq!(Shortcut::parse(&shortcut.name()), Some(shortcut));
        }
        assert_eq!(Shortcut::parse("rightOption").unwrap().name(), "double:rightOption");
        assert_eq!(Shortcut::parse("holdFn").unwrap().name(), "hold:fn");
        assert_eq!(Shortcut::DEFAULT, Shortcut::Double(Key::RightOption));
    }
    #[test]
    fn every_modifier_parses_for_double_and_hold() {
        for key in Key::ALL {
            assert_eq!(Shortcut::parse(&format!("double:{}", key.name())), Some(Shortcut::Double(key)));
            assert_eq!(Shortcut::parse(&format!("hold:{}", key.name())), Some(Shortcut::Hold(key)));
        }
        assert_eq!(Shortcut::parse("hold:leftControl"), Some(Shortcut::Hold(Key::LeftControl)));
        assert_eq!(Shortcut::parse("double:rightShift"), Some(Shortcut::Double(Key::RightShift)));
    }
    #[test]
    fn combinations_parse_and_print_canonically() {
        let space = Combo { modifiers: MOD_CONTROL | MOD_OPTION, code: 49 };
        assert_eq!(Shortcut::parse("press:control+option+key49"), Some(Shortcut::Press(space)));
        assert_eq!(Shortcut::parse("press:option+control+key49"), Some(Shortcut::Press(space)), "any order");
        assert_eq!(Shortcut::parse("press:option+control+key49").unwrap().name(), "press:control+option+key49");
        assert_eq!(Shortcut::parse("hold:option+key2"), Some(Shortcut::HoldCombo(Combo { modifiers: MOD_OPTION, code: 2 })));
        assert_eq!(Shortcut::parse("press:key96"), Some(Shortcut::Press(Combo { modifiers: 0, code: 96 })));
        assert_eq!(Shortcut::parse("hold:key0"), Some(Shortcut::HoldCombo(Combo { modifiers: 0, code: 0 })));
        let all = Shortcut::parse("press:command+shift+option+control+key12").unwrap();
        assert_eq!(all.name(), "press:control+option+shift+command+key12");
        assert_eq!(Combo::parse("control+option+shift+command+key12").unwrap().carbon_modifiers(), 0x1b00);
        assert_eq!(Combo::parse("command+key49").unwrap().carbon_modifiers(), 0x100);
    }
    #[test]
    fn invalid_names_are_refused() {
        for name in ["", "Off", "holdRightCommand", "double:", "double:option", "double:key49", "hold:", "hold:control",
            "press:", "press:control", "press:control+", "press:control+key", "press:control+keyx", "press:control+key049",
            "press:control+key-1", "press:control+key128", "press:control+key58", "press:control+key57", "press:control+control+key1",
            "press:fn+key1", "press:leftOption+key1", "press:control+key1+option", "press:rightOption", "triple:fn", "double:fn:x"] {
            assert_eq!(Shortcut::parse(name), None, "{name:?}");
        }
    }
    #[test]
    fn shortcut_conflicts() {
        let refused = |name: &str| Shortcut::parse(name).unwrap().conflict();
        // Modifier shortcuts are allowed; holds on a chord key disable the chord.
        for name in ["double:rightOption", "hold:rightOption", "rightOption", "holdRightOption", "hold:rightCommand"] {
            assert_eq!(refused(name), None, "{name}");
        }
        for name in ["off", "double:rightCommand", "double:leftOption", "hold:leftOption", "double:fn", "hold:fn", "hold:leftCommand",
            "double:rightControl", "hold:rightShift", "press:control+option+key49", "hold:option+key2", "press:key96", "hold:key122",
            "press:shift+key96", "press:command+shift+key9", "press:option+command+key9", "press:command+key49"] {
            assert_eq!(refused(name), None, "{name}");
        }
        assert_eq!(refused("press:key49"), Some("Add a modifier such as ⌃, ⌥ or ⌘"));
        assert_eq!(refused("hold:key0"), Some("Add a modifier such as ⌃, ⌥ or ⌘"));
        assert_eq!(refused("press:shift+key0"), Some("Shift alone would block typing. Add ⌃, ⌥ or ⌘"));
        assert_eq!(refused("press:command+key9"), Some("Operator pastes with ⌘V"));
        assert_eq!(refused("hold:command+key8"), Some("Every app uses this shortcut"));
        assert_eq!(refused("press:command+key48"), Some("Every app uses this shortcut"));
    }
    #[test]
    fn left_and_right_sides_are_told_apart_for_every_modifier() {
        for key in Key::ALL {
            for other in Key::ALL.into_iter().filter(|k| *k != key) {
                // Only the other key is down: never this key.
                assert!(!key.down(bits(other)), "{key:?} saw {other:?}");
            }
            assert!(key.down(bits(key)));
            assert!(!key.others(bits(key)), "{key:?} alone is standalone");
        }
        // Both sides of one kind: each sees the other as another modifier.
        let both = bits(Key::LeftShift) | bits(Key::RightShift);
        assert!(Key::LeftShift.others(both) && Key::RightShift.others(both));
        // Only the generic mask (a virtual keyboard): both sides count as down.
        assert!(Key::LeftControl.down(CONTROL) && Key::RightControl.down(CONTROL));
    }
    #[test]
    fn every_hold_cancels_when_another_modifier_arrives() {
        for key in Key::ALL {
            let other = if key == Key::LeftShift { Key::RightShift } else { Key::LeftShift };
            let mut g = Gesture::new(Shortcut::Hold(key));
            press(&mut g, key, 1.0);
            assert_eq!(g.hold_due(g.pending_hold().unwrap()), Some("holdStart"), "{key:?}");
            assert_eq!(g.flags(other.code(), bits(key) | bits(other), 1.5), Some("holdCancel"), "{key:?}");
            assert_eq!(release(&mut g, key, 1.6), None);
        }
    }
    #[test]
    fn combinations_leave_modifier_taps_and_the_chord_alone() {
        let mut g = Gesture::new(Shortcut::parse("press:control+option+key49").unwrap());
        for key in Key::ALL { assert!(double_tap(&mut g, key, 1.0).iter().all(Option::is_none), "{key:?}"); }
        assert!(Shortcut::parse("hold:option+command+key2").unwrap().allows_command_chord());
        // The chord still works with a combination (Operator).
        g.flags(61, 0x80040, 5.0);
        g.flags(54, 0x180050, 5.05);
        g.flags(54, 0x80040, 5.1);
        assert_eq!(g.flags(61, 0, 5.15), Some("command"));
    }

    mod capture {
        use super::super::*;
        use super::bits;
        fn tap(c: &mut Capture, key: Key) -> Option<Captured> {
            assert_eq!(c.flags(key.code(), bits(key)), None);
            c.flags(key.code(), 0)
        }
        #[test]
        fn a_modifier_alone_records_its_double_tap() {
            for key in Key::ALL {
                let expected = Shortcut::Double(key).conflict().map_or_else(|| Captured::Shortcut(format!("double:{}", key.name())), Captured::Error);
                assert_eq!(tap(&mut Capture::default(), key), Some(expected), "{key:?}");
            }
            assert_eq!(tap(&mut Capture::default(), Key::LeftOption), Some(Captured::Shortcut("double:leftOption".into())));
            // Operator records its own right ⌥ shortcut.
            let right = Captured::Shortcut("double:rightOption".into());
            assert_eq!(tap(&mut Capture::default(), Key::RightOption), Some(right));
            // Any duration: a long press is recorded the same way (no timing at all).
            let mut c = Capture::default();
            assert_eq!(c.flags(55, bits(Key::LeftCommand)), None);
            assert_eq!(c.flags(55, 0), Some(Captured::Shortcut("double:leftCommand".into())));
        }
        #[test]
        fn several_modifiers_without_a_key_are_refused() {
            let mut c = Capture::default();
            assert_eq!(c.flags(59, bits(Key::LeftControl)), None);
            assert_eq!(c.flags(58, bits(Key::LeftControl) | bits(Key::LeftOption)), None);
            assert_eq!(c.flags(59, bits(Key::LeftOption)), None, "left Option is still down");
            assert_eq!(c.flags(58, 0), Some(Captured::Error("Use one modifier alone, or add a key")));
            // Left and right of one kind count as two.
            let mut c = Capture::default();
            c.flags(56, bits(Key::LeftShift));
            c.flags(60, bits(Key::LeftShift) | bits(Key::RightShift));
            c.flags(56, bits(Key::RightShift));
            assert_eq!(c.flags(60, 0), Some(Captured::Error("Use one modifier alone, or add a key")));
        }
        #[test]
        fn a_modifier_held_before_recording_started_is_ignored() {
            let mut c = Capture::default();
            assert_eq!(c.flags(55, 0), None, "release of a key pressed before");
            assert_eq!(tap(&mut c, Key::Fn), Some(Captured::Shortcut("double:fn".into())));
        }
        #[test]
        fn modifiers_and_a_key_record_a_combination() {
            let mut c = Capture::default();
            c.flags(59, bits(Key::LeftControl));
            c.flags(61, bits(Key::LeftControl) | bits(Key::RightOption));
            // Sides are not told apart; fn (arrow keys, F-keys) is ignored.
            assert_eq!(c.key_down(49, bits(Key::LeftControl) | bits(Key::RightOption) | FUNCTION), Some(Captured::Shortcut("press:control+option+key49".into())));
            assert_eq!(Capture::default().key_down(2, OPTION | RIGHT_OPTION), Some(Captured::Shortcut("press:option+key2".into())));
            assert_eq!(Capture::default().key_down(53, OPTION), Some(Captured::Shortcut("press:option+key53".into())), "⌥Escape");
        }
        #[test]
        fn a_key_alone_needs_a_modifier_unless_it_is_a_function_key() {
            assert_eq!(Capture::default().key_down(0, 0), Some(Captured::Error("Add a modifier such as ⌃, ⌥ or ⌘")));
            assert_eq!(Capture::default().key_down(123, FUNCTION), Some(Captured::Error("Add a modifier such as ⌃, ⌥ or ⌘")), "an arrow key");
            for code in FUNCTION_KEYS {
                assert_eq!(Capture::default().key_down(code as i64, FUNCTION), Some(Captured::Shortcut(format!("press:key{code}"))));
            }
            assert_eq!(Capture::default().key_down(0, SHIFT | LEFT_SHIFT), Some(Captured::Error("Shift alone would block typing. Add ⌃, ⌥ or ⌘")));
            assert_eq!(Capture::default().key_down(9, COMMAND | LEFT_COMMAND), Some(Captured::Error("Operator pastes with ⌘V")));
        }
        #[test]
        fn escape_alone_cancels() {
            assert_eq!(Capture::default().key_down(53, 0), Some(Captured::Cancelled));
            assert_eq!(Captured::Cancelled.payload(), serde_json::json!({"cancelled": true}));
            assert_eq!(Captured::Error("x").payload(), serde_json::json!({"error": "x"}));
            assert_eq!(Captured::Shortcut("double:fn".into()).payload(), serde_json::json!({"shortcut": "double:fn"}));
        }
        #[test]
        fn recorded_shortcuts_parse_back() {
            for result in [tap(&mut Capture::default(), Key::LeftControl), Capture::default().key_down(49, CONTROL | OPTION)] {
                let Some(Captured::Shortcut(name)) = result else { panic!("{result:?}") };
                assert_eq!(Shortcut::parse(&name).map(Shortcut::name), Some(name));
            }
        }
    }
}
