//! The dictation shortcut as a key combination (`press:<combo>`, `hold:<combo>`): a Carbon hot key,
//! so macOS consumes the keystroke instead of passing it to the focused app. Registered on the
//! main thread with its own ID (2); Escape's hot key (escape.rs) is ID 1. Carbon calls the
//! handlers installed on the application target one after another until one handles the event;
//! each handler returns eventNotHandledErr for IDs it does not own, so neither swallows the other.
use crate::keyboard::{Combo, Shortcut};
use serde_json::json;
use std::{ffi::c_void, ptr, sync::{mpsc, Mutex}, time::Duration};

type Ref = *mut c_void;
#[repr(C)]
#[derive(Default)]
struct HotKeyId { signature: u32, id: u32 }
#[repr(C)]
struct EventType { class: u32, kind: u32 }
const SIGNATURE: u32 = u32::from_be_bytes(*b"drft");
const ID: u32 = 2;
const KEYBOARD: u32 = u32::from_be_bytes(*b"keyb");
const DIRECT_OBJECT: u32 = u32::from_be_bytes(*b"----");
const HOTKEY_ID: u32 = u32::from_be_bytes(*b"hkid");
const PRESSED: u32 = 5;
const RELEASED: u32 = 6;
const NOT_HANDLED: i32 = -9874;
#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn GetApplicationEventTarget() -> Ref;
    fn InstallEventHandler(target: Ref, callback: unsafe extern "C" fn(Ref, Ref, Ref) -> i32,
        count: u32, events: *const EventType, data: Ref, handler: *mut Ref) -> i32;
    fn RegisterEventHotKey(code: u32, modifiers: u32, id: HotKeyId, target: Ref, options: u32, key: *mut Ref) -> i32;
    fn UnregisterEventHotKey(key: Ref) -> i32;
    fn GetEventParameter(event: Ref, name: u32, kind: u32, actual: *mut u32,
        size: u32, actual_size: *mut u32, data: Ref) -> i32;
    fn GetEventKind(event: Ref) -> u32;
}

/// What the registered combination does: `press:` toggles, `hold:` records while held.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Binding { pub combo: Combo, pub hold: bool }
impl Binding {
    pub fn of(shortcut: Shortcut) -> Option<Binding> {
        match shortcut {
            Shortcut::Press(combo) => Some(Binding { combo, hold: false }),
            Shortcut::HoldCombo(combo) => Some(Binding { combo, hold: true }),
            _ => None,
        }
    }
}

/// The gesture for a hot key event. `down` ignores key repeat: one press, one gesture.
pub fn gesture(binding: Binding, kind: u32, down: &mut bool) -> Option<&'static str> {
    match kind {
        PRESSED if !*down => {
            *down = true;
            Some(if binding.hold { "holdStart" } else { "toggle" })
        }
        RELEASED if *down => {
            *down = false;
            binding.hold.then_some("holdEnd")
        }
        _ => None,
    }
}

#[derive(Default)]
struct State {
    handler: bool,
    /// The shortcut's combination, if it is one.
    wanted: Option<Binding>,
    /// What Carbon has registered now.
    key: Option<(usize, Binding)>,
    /// Operator's shortcut recorder is listening: nothing is registered meanwhile.
    suspended: bool,
    down: bool,
    error: i32,
}
static STATE: Mutex<State> = Mutex::new(State { handler: false, wanted: None, key: None, suspended: false, down: false, error: 0 });

pub fn status() -> serde_json::Value {
    let state = STATE.lock();
    let (registered, error) = state.map(|s| (s.key.is_some(), s.error)).unwrap_or((false, 0));
    json!({"registered": registered, "error": error})
}

unsafe extern "C" fn event(_: Ref, event: Ref, _: Ref) -> i32 {
    let mut id = HotKeyId::default();
    if GetEventParameter(event, DIRECT_OBJECT, HOTKEY_ID, ptr::null_mut(),
        std::mem::size_of::<HotKeyId>() as u32, ptr::null_mut(), &mut id as *mut _ as Ref) != 0
        || id.signature != SIGNATURE || id.id != ID { return NOT_HANDLED; }
    let kind = GetEventKind(event);
    let (gesture, app) = {
        // try_lock: never block (or deadlock) the main thread inside a Carbon callback.
        let Ok(mut state) = STATE.try_lock() else { return 0 };
        let Some((_, binding)) = state.key else { return 0 };
        (gesture(binding, kind, &mut state.down), APP.lock().ok().and_then(|a| a.clone()))
    };
    if let (Some(gesture), Some(app)) = (gesture, app) { crate::keyboard::emit_gesture(&app, gesture); }
    0
}
static APP: Mutex<Option<tauri::AppHandle>> = Mutex::new(None);

fn message(code: i32) -> String {
    match code {
        -9878 => "macOS or another app already uses this shortcut".into(),
        -9879 => "macOS does not accept this shortcut".into(),
        _ => format!("macOS refused this shortcut (error {code})"),
    }
}

/// Makes Carbon's registration match `wanted` (nothing while suspended). Main thread only.
fn sync(state: &mut State, app: &tauri::AppHandle) -> Result<(), String> {
    let wanted = if state.suspended { None } else { state.wanted };
    if state.key.map(|(_, b)| b.combo) == wanted.map(|b| b.combo) {
        // Same keys (or none): only press/hold may have changed.
        if let (Some((key, _)), Some(binding)) = (state.key, wanted) { state.key = Some((key, binding)); }
        return Ok(());
    }
    if let Some((key, _)) = state.key.take() {
        state.error = unsafe { UnregisterEventHotKey(key as Ref) };
        state.down = false;
    }
    let Some(binding) = wanted else { return Ok(()) };
    unsafe {
        let target = GetApplicationEventTarget();
        if !state.handler {
            if let Ok(mut current) = APP.lock() { *current = Some(app.clone()); }
            let events = [EventType { class: KEYBOARD, kind: PRESSED }, EventType { class: KEYBOARD, kind: RELEASED }];
            let mut handler = ptr::null_mut();
            let code = InstallEventHandler(target, event, events.len() as u32, events.as_ptr(), ptr::null_mut(), &mut handler);
            state.error = code;
            if code != 0 { return Err(message(code)); }
            state.handler = true;
        }
        let mut key = ptr::null_mut();
        let code = RegisterEventHotKey(binding.combo.code as u32, binding.combo.carbon_modifiers(),
            HotKeyId { signature: SIGNATURE, id: ID }, target, 0, &mut key);
        state.error = code;
        if code != 0 { return Err(message(code)); }
        state.key = Some((key as usize, binding));
        state.down = false;
    }
    Ok(())
}

/// Runs `f` on the main thread and waits for its result. Already on the main thread (Tauri runs
/// sync commands there), Tauri calls it at once.
fn on_main<T: Send + 'static>(app: &tauri::AppHandle, f: impl FnOnce(&tauri::AppHandle) -> T + Send + 'static) -> Option<T> {
    let (sender, receiver) = mpsc::channel();
    let handle = app.clone();
    app.run_on_main_thread(move || { let _ = sender.send(f(&handle)); }).ok()?;
    receiver.recv_timeout(Duration::from_secs(2)).ok()
}

/// Registers the shortcut's combination (or none for other kinds). On failure the previous
/// registration stays and the error says why.
pub fn apply(app: &tauri::AppHandle, shortcut: Shortcut) -> Result<(), String> {
    let wanted = Binding::of(shortcut);
    on_main(app, move |app| {
        let mut state = STATE.lock().map_err(|e| e.to_string())?;
        let previous = state.wanted;
        state.wanted = wanted;
        sync(&mut state, app).inspect_err(|_| {
            state.wanted = previous;
            let _ = sync(&mut state, app);
        })
    })
    .unwrap_or_else(|| Err("The shortcut could not be registered".into()))
}

/// The shortcut recorder: unregister the combination while it listens (so the same keys can be
/// recorded again), register it again afterwards. Does not wait.
pub fn suspend(app: &tauri::AppHandle, suspended: bool) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        if let Ok(mut state) = STATE.lock() {
            state.suspended = suspended;
            let _ = sync(&mut state, &handle);
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    fn binding(hold: bool) -> Binding { Binding { combo: Combo::parse("control+option+key49").unwrap(), hold } }
    #[test]
    fn a_press_combination_toggles_once_per_press() {
        let mut down = false;
        assert_eq!(gesture(binding(false), PRESSED, &mut down), Some("toggle"));
        assert_eq!(gesture(binding(false), PRESSED, &mut down), None, "key repeat");
        assert_eq!(gesture(binding(false), RELEASED, &mut down), None);
        assert_eq!(gesture(binding(false), PRESSED, &mut down), Some("toggle"));
    }
    #[test]
    fn a_hold_combination_starts_at_once_and_release_finishes() {
        let mut down = false;
        assert_eq!(gesture(binding(true), RELEASED, &mut down), None, "a release without a press");
        assert_eq!(gesture(binding(true), PRESSED, &mut down), Some("holdStart"));
        assert_eq!(gesture(binding(true), PRESSED, &mut down), None, "key repeat");
        assert_eq!(gesture(binding(true), RELEASED, &mut down), Some("holdEnd"));
    }
    #[test]
    fn only_combinations_are_registered() {
        assert_eq!(Binding::of(Shortcut::parse("press:command+shift+key2").unwrap()).map(|b| b.hold), Some(false));
        assert_eq!(Binding::of(Shortcut::parse("hold:option+key2").unwrap()).map(|b| b.hold), Some(true));
        for name in ["off", "double:fn", "hold:leftControl"] { assert_eq!(Binding::of(Shortcut::parse(name).unwrap()), None); }
    }
}
