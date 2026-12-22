use serde_json::{json, Value};
use std::sync::Mutex;
#[cfg(target_os = "macos")]
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};
use tauri::{Emitter, Manager, State};

// NSWindowCollectionBehavior: all Spaces, stationary, ignoresCycle,
// fullScreenAuxiliary, and canJoinAllApplications. The last flag lets this
// passive window join another app's full-screen Space and Stage Manager set.
pub(crate) const OVERLAY_COLLECTION_BEHAVIOR: usize = (1 << 0) | (1 << 4) | (1 << 6) | (1 << 8) | (1 << 18);

struct Snapshot {
    phase: String,
    level: f64,
    /// Nineteen band levels for the waveform (low on the left). Empty before the first frame.
    bands: Vec<f64>,
    /// Live words while recording (Operator's Stream text). Empty keeps the pill alone.
    text: String,
    revision: u64,
    generation: u64,
    processing_started: Option<Instant>,
}
impl Default for Snapshot {
    fn default() -> Self {
        Self {
            phase: "hidden".into(),
            level: 0.0,
            bands: Vec::new(),
            text: String::new(),
            revision: 0,
            generation: 0,
            processing_started: None,
        }
    }
}
#[derive(Default)]
pub struct Overlay(
    Mutex<Snapshot>,
    // AppKit owns a retained panel for the app's lifetime. Access only on the main thread.
    #[cfg(target_os = "macos")] AtomicUsize,
);

#[cfg(target_os = "macos")]
fn native_overlay(window: &tauri::WebviewWindow) -> tauri::Result<*mut objc2::runtime::AnyObject> {
    let panel = window.app_handle().state::<Overlay>().1.load(Ordering::Relaxed);
    if panel != 0 {
        Ok(panel as *mut objc2::runtime::AnyObject)
    } else {
        Ok(window.ns_window()? as *mut objc2::runtime::AnyObject)
    }
}
fn payload(s: &Snapshot) -> Value {
    json!({"phase":s.phase,"level":s.level,"bands":s.bands,"text":s.text,"revision":s.revision})
}

/// The pill stays on the bottom edge. Words grow the window upward and keep it centered.
fn fit_overlay(window: &tauri::WebviewWindow, text: &str) {
    #[cfg(target_os = "macos")]
    unsafe {
        use objc2_foundation::{NSPoint, NSRect, NSSize};
        let (width, height) = if text.is_empty() { (148.0, 68.0) } else { (420.0, 128.0) };
        let Ok(native) = native_overlay(window) else { return };
        let frame: NSRect = objc2::msg_send![native, frame];
        if (frame.size.width - width).abs() < 0.5 && (frame.size.height - height).abs() < 0.5 {
            return;
        }
        let next = NSRect {
            origin: NSPoint::new(frame.origin.x + (frame.size.width - width) / 2.0, frame.origin.y),
            size: NSSize { width, height },
        };
        let _: () = objc2::msg_send![native, setFrame: next, display: false];
    }
}
#[tauri::command]
pub fn overlay_snapshot(overlay: State<Overlay>) -> Value {
    payload(&overlay.0.lock().unwrap())
}

pub fn setup(app: &tauri::AppHandle) -> tauri::Result<()> {
    let window = app.get_webview_window("overlay").expect("overlay window");
    window.set_ignore_cursor_events(true)?;
    #[cfg(target_os = "macos")]
    unsafe {
        use objc2::{class, msg_send, runtime::AnyObject};
        use objc2_foundation::NSRect;
        // An ordinary NSWindow cannot join another app's full-screen Space.
        // Host the existing webview in a non-activating NSPanel instead. Keep
        // Tauri's hidden window for its webview/event ownership; do not reclass it.
        let original = window.ns_window()? as *mut AnyObject;
        let frame: NSRect = msg_send![original, frame];
        let allocated: *mut AnyObject = msg_send![class!(NSPanel), alloc];
        let panel: *mut AnyObject = msg_send![allocated,
            initWithContentRect: frame, styleMask: (1usize << 7), backing: 2usize, defer: false];
        assert!(!panel.is_null(), "overlay panel");
        let _: () = msg_send![panel, setReleasedWhenClosed: false];
        let title: *mut AnyObject = msg_send![original, title];
        let _: () = msg_send![panel, setTitle: title];
        let _: () = msg_send![panel, setOpaque: false];
        let clear: *mut AnyObject = msg_send![class!(NSColor), clearColor];
        let _: () = msg_send![panel, setBackgroundColor: clear];
        let _: () = msg_send![panel, setHasShadow: false];
        let _: () = msg_send![panel, setIgnoresMouseEvents: true];
        let _: () = msg_send![panel, setLevel: 25isize];
        let _: () = msg_send![panel, setHidesOnDeactivate: false];
        let _: () = msg_send![panel, setCollectionBehavior: OVERLAY_COLLECTION_BEHAVIOR];
        let content: *mut AnyObject = msg_send![original, contentView];
        let _: *mut AnyObject = msg_send![content, retain];
        // An empty view stays behind, never none: tao reads the hidden window's content view when
        // the display changes and aborts the app when there is none (2026-10-11, reproduced in a VM).
        let empty: *mut AnyObject = msg_send![class!(NSView), alloc];
        let empty: *mut AnyObject = msg_send![empty, initWithFrame: frame];
        let _: () = msg_send![original, setContentView: empty];
        let _: () = msg_send![empty, release];
        let _: () = msg_send![panel, setContentView: content];
        let _: () = msg_send![content, release];
        app.state::<Overlay>().1.store(panel as usize, Ordering::Relaxed);
    }
    Ok(())
}

// Run updates on the main thread to keep state, native visibility, and events ordered.
pub fn receive(app: &tauri::AppHandle, event: &Value) {
    let handle = app.clone();
    let event = event.clone();
    let _ = app.run_on_main_thread(move || apply(&handle, event));
}
fn apply(app: &tauri::AppHandle, event: Value) {
    let overlay = app.state::<Overlay>();
    let mut state = overlay.0.lock().unwrap();
    let Some(window) = app.get_webview_window("overlay") else {
        return;
    };
    if event["type"] == "streamText" {
        if state.phase != "recording" {
            return;
        }
        let text = event["text"].as_str().unwrap_or("").trim().to_string();
        if text.is_empty() || text == state.text {
            return;
        }
        state.text = text;
        state.revision += 1;
        fit_overlay(&window, &state.text);
        let _ = window.emit("overlay-state", payload(&state));
        return;
    }
    if event["type"] == "level" {
        if state.phase != "recording" {
            return;
        }
        state.level = event["level"].as_f64().unwrap_or(0.0).clamp(0.0, 1.0);
        state.bands = event["bands"]
            .as_array()
            .map(|bands| bands.iter().filter_map(|band| band.as_f64()).map(|band| band.clamp(0.0, 1.0)).collect())
            .unwrap_or_default();
    } else {
        let phase = event["state"].as_str().unwrap_or("hidden");
        state.generation += 1;
        if phase == "complete" {
            if let Some(remaining) = state
                .processing_started
                .and_then(|t| Duration::from_millis(250).checked_sub(t.elapsed()))
            {
                let generation = state.generation;
                let handle = app.clone();
                std::thread::spawn(move || {
                    std::thread::sleep(remaining);
                    let app = handle.clone();
                    let _ = handle.run_on_main_thread(move || {
                        if app.state::<Overlay>().0.lock().unwrap().generation == generation {
                            apply(&app, json!({"type":"feedback","state":"hidden"}));
                        }
                    });
                });
                return;
            }
        }
        let phase = match phase {
            "recording" | "transcribing" | "loading" | "arming" => phase,
            _ => "hidden",
        };
        if phase == "hidden" {
            #[cfg(target_os = "macos")]
            unsafe {
                if let Ok(native) = native_overlay(&window) {
                    let _: () = objc2::msg_send![native, orderOut: std::ptr::null_mut::<objc2::runtime::AnyObject>()];
                }
            }
            #[cfg(not(target_os = "macos"))]
            let _ = window.hide();
        } else if state.phase == "hidden" {
            unsafe {
                if let Ok(native) = native_overlay(&window) {
                    use objc2::{class, msg_send, runtime::AnyObject};
                    use objc2_foundation::{NSPoint, NSRect};
                    // Stay in AppKit logical, bottom-left coordinates throughout.
                    // Tao's cursor_position scales by the main screen, while its
                    // monitor_from_point compares against unscaled CGDisplayBounds.
                    // Mixing them can miss the monitor entirely on Retina displays.
                    let cursor: NSPoint = msg_send![class!(NSEvent), mouseLocation];
                    let screens: *mut AnyObject = msg_send![class!(NSScreen), screens];
                    let count: usize = msg_send![screens, count];
                    let mut selected: *mut AnyObject = msg_send![class!(NSScreen), mainScreen];
                    for index in 0..count {
                        let screen: *mut AnyObject = msg_send![screens, objectAtIndex: index];
                        let frame: NSRect = msg_send![screen, frame];
                        if cursor.x >= frame.origin.x && cursor.x < frame.origin.x + frame.size.width
                            && cursor.y >= frame.origin.y && cursor.y < frame.origin.y + frame.size.height {
                            selected = screen;
                            break;
                        }
                    }
                    if !selected.is_null() {
                        let visible: NSRect = msg_send![selected, visibleFrame];
                        let frame: NSRect = msg_send![native, frame];
                        // 12pt transparent padding + 12pt window offset = 24pt pill gap.
                        let origin = NSPoint::new(visible.origin.x + (visible.size.width - frame.size.width) / 2.0,
                                                  visible.origin.y + 12.0);
                        let _: () = msg_send![native, setFrameOrigin: origin];
                        #[cfg(debug_assertions)] {
                            let actual: NSRect = msg_send![native, frame];
                            eprintln!("Operator overlay: screen={:?}, window={:?}", visible, actual);
                        }
                    }
                    // Do not use makeKeyAndOrderFront: the paste target must keep focus.
                    let _: () = msg_send![native, orderFrontRegardless];
                }
            }
        }
        if phase != state.phase {
            state.processing_started = if phase == "transcribing" {
                Some(Instant::now())
            } else {
                None
            };
        }
        state.phase = phase.into();
        state.level = 0.0;
        state.bands.clear();
        if state.phase != "recording" {
            state.text.clear();
        }
        fit_overlay(&window, &state.text);
    }
    state.revision += 1;
    // Broadcast: the overlay and the main window's status card both listen.
    let _ = window.emit("overlay-state", payload(&state));
}
