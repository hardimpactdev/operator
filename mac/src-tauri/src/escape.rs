//! Registered system shortcuts, rather than a passive key listener. Escape is
//! reserved only during capture (and command work). Carbon owns routing and consumption
//! instead of relying on the passive event tap, which Secure Input can restrict.
//! Return and keypad Enter are reserved while recording: they finish the dictation and
//! press Return once the text is pasted ("submit").
use std::{ffi::c_void, ptr, sync::{Mutex, atomic::{AtomicBool, AtomicI32, Ordering}}};
use tauri::{Emitter, Manager};
use serde_json::json;

type Ref = *mut c_void;
#[repr(C)]
#[derive(Default)]
struct HotKeyId { signature: u32, id: u32 }
#[repr(C)]
struct EventType { class: u32, kind: u32 }
const SIGNATURE: u32 = u32::from_be_bytes(*b"drft");
const KEYBOARD: u32 = u32::from_be_bytes(*b"keyb");
const DIRECT_OBJECT: u32 = u32::from_be_bytes(*b"----");
const HOTKEY_ID: u32 = u32::from_be_bytes(*b"hkid");
#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn GetApplicationEventTarget() -> Ref;
    fn InstallEventHandler(target: Ref, callback: unsafe extern "C" fn(Ref, Ref, Ref) -> i32,
        count: u32, events: *const EventType, data: Ref, handler: *mut Ref) -> i32;
    fn RegisterEventHotKey(code: u32, modifiers: u32, id: HotKeyId, target: Ref, options: u32, key: *mut Ref) -> i32;
    fn UnregisterEventHotKey(key: Ref) -> i32;
    fn GetEventParameter(event: Ref, name: u32, kind: u32, actual: *mut u32,
        size: u32, actual_size: *mut u32, data: Ref) -> i32;
}
#[derive(Default)]
pub struct EscapeShortcut { handler: bool, key: Option<usize>, submit: Vec<usize> }
static REGISTERED: AtomicBool = AtomicBool::new(false);
static SUBMIT: AtomicBool = AtomicBool::new(false);
static LAST_ERROR: AtomicI32 = AtomicI32::new(0);
pub fn registered() -> bool { REGISTERED.load(Ordering::Relaxed) }
/// Return and keypad Enter (key codes 36, 76) are reserved for "submit" right now.
pub fn submit_registered() -> bool { SUBMIT.load(Ordering::Relaxed) }
/// Hot key IDs: Escape 1 (the dictation combination in hotkey.rs is 2), Return 3, keypad Enter 4.
const SUBMIT_KEYS: [(u32, u32); 2] = [(36, 3), (76, 4)];
pub fn status() -> serde_json::Value {
    json!({"registered": REGISTERED.load(Ordering::Relaxed), "error": LAST_ERROR.load(Ordering::Relaxed)})
}
pub fn captures(status: &str) -> bool { matches!(status, "arming" | "recording") }

unsafe extern "C" fn pressed(_: Ref, event: Ref, data: Ref) -> i32 {
    let mut id = HotKeyId::default();
    if GetEventParameter(event, DIRECT_OBJECT, HOTKEY_ID, ptr::null_mut(),
        std::mem::size_of::<HotKeyId>() as u32, ptr::null_mut(), &mut id as *mut _ as Ref) != 0
        || id.signature != SIGNATURE { return -9874; }
    let gesture = match id.id { 1 => "escape", 3 | 4 => "submit", _ => return -9874 };
    let app = &*(data as *const tauri::AppHandle);
    let _ = app.emit("worker", json!({"type":"gesture","engine":"native","gesture":gesture}));
    0
}

/// `enabled`: Escape; `submit`: Return and keypad Enter (while recording).
pub fn update(app: &tauri::AppHandle, enabled: bool, submit: bool) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        let state = handle.state::<Mutex<EscapeShortcut>>();
        let mut state = state.lock().unwrap();
        if !submit && !state.submit.is_empty() {
            for key in state.submit.drain(..) { unsafe { UnregisterEventHotKey(key as Ref); } }
            SUBMIT.store(false, Ordering::Relaxed);
        }
        if !enabled {
            if let Some(key) = state.key {
                let code = unsafe { UnregisterEventHotKey(key as Ref) };
                LAST_ERROR.store(code, Ordering::Relaxed);
                if code == 0 { state.key = None; REGISTERED.store(false, Ordering::Relaxed); }
            }
            return;
        }
        if state.key.is_some() && (!submit || !state.submit.is_empty()) { return; }
        unsafe {
            let target = GetApplicationEventTarget();
            if !state.handler {
                // The handler and its AppHandle live for the application lifetime.
                let data = Box::into_raw(Box::new(handle.clone()));
                let event = EventType { class: KEYBOARD, kind: 5 };
                let mut handler = ptr::null_mut();
                let code = InstallEventHandler(target, pressed, 1, &event, data as Ref, &mut handler);
                if code != 0 {
                    drop(Box::from_raw(data)); LAST_ERROR.store(code, Ordering::Relaxed); return;
                }
                state.handler = true;
            }
            if state.key.is_none() {
                let mut key = ptr::null_mut();
                let code = RegisterEventHotKey(53, 0, HotKeyId { signature: SIGNATURE, id: 1 }, target, 0, &mut key);
                LAST_ERROR.store(code, Ordering::Relaxed);
                if code == 0 { state.key = Some(key as usize); REGISTERED.store(true, Ordering::Relaxed); }
            }
            if submit && state.submit.is_empty() {
                for (code, id) in SUBMIT_KEYS {
                    let mut key = ptr::null_mut();
                    if RegisterEventHotKey(code, 0, HotKeyId { signature: SIGNATURE, id }, target, 0, &mut key) == 0 {
                        state.submit.push(key as usize);
                    }
                }
                SUBMIT.store(!state.submit.is_empty(), Ordering::Relaxed);
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::captures;
    #[test]
    fn reserve_escape_only_during_capture() {
        for state in ["arming", "recording"] { assert!(captures(state)); }
        for state in ["idle", "ready", "loading", "transcribing", "importing", "error"] { assert!(!captures(state)); }
    }
}
