use std::sync::Mutex;
#[cfg(target_os = "macos")]
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};
use tauri::{Emitter, Manager};

static DISMISSED: Mutex<Option<Instant>> = Mutex::new(None);
static SHOWN: Mutex<Option<Instant>> = Mutex::new(None);
/// The NSPanel that hosts the menu-bar panel's webview. AppKit retains it for the app's
/// lifetime. Main thread only.
#[cfg(target_os = "macos")]
static PANEL: AtomicUsize = AtomicUsize::new(0);

/// A non-activating NSPanel that can still become key (keyboard: Escape, ⌘, and ⌘Q) and
/// closes when it stops being key, like a menu. Borderless panels refuse key by default.
#[cfg(target_os = "macos")]
fn panel_class() -> &'static objc2::runtime::AnyClass {
    use objc2::runtime::{AnyClass, AnyObject, Bool, ClassBuilder, Sel};
    use objc2::{class, msg_send, sel};
    static CLASS: std::sync::OnceLock<&'static AnyClass> = std::sync::OnceLock::new();
    unsafe extern "C-unwind" fn can_become_key(_: &AnyObject, _: Sel) -> Bool {
        Bool::YES
    }
    unsafe extern "C-unwind" fn resign_key(this: &AnyObject, _: Sel) {
        let _: () = msg_send![super(this, class!(NSPanel)), resignKeyWindow];
        // The click that opened the panel can end its key status at once; keep it open then.
        if SHOWN.lock().ok().is_some_and(|shown| shown.is_some_and(|time| time.elapsed() < Duration::from_millis(400))) {
            return;
        }
        let _: () = msg_send![this, orderOut: std::ptr::null_mut::<AnyObject>()];
        if let Ok(mut dismissed) = DISMISSED.lock() {
            *dismissed = Some(Instant::now());
        }
    }
    CLASS.get_or_init(|| {
        let mut builder = ClassBuilder::new(c"OperatorMenuPanel", class!(NSPanel)).expect("OperatorMenuPanel class");
        unsafe {
            builder.add_method(sel!(canBecomeKeyWindow), can_become_key as unsafe extern "C-unwind" fn(_, _) -> _);
            builder.add_method(sel!(resignKeyWindow), resign_key as unsafe extern "C-unwind" fn(_, _));
        }
        builder.register()
    })
}

pub fn setup(app: &tauri::AppHandle) -> tauri::Result<()> {
    let window = app.get_webview_window("history").expect("history window");
    #[cfg(target_os = "macos")]
    unsafe {
        use objc2::{class, msg_send, runtime::AnyObject};
        use objc2_foundation::NSRect;
        // An ordinary NSWindow cannot join another app's full-screen Space (// the panel stayed off screen there). Host the webview in a non-activating NSPanel, as
        // overlay.rs does; Tauri's window stays hidden and keeps the webview and its events.
        let original = window.ns_window()? as *mut AnyObject;
        let frame: NSRect = msg_send![original, frame];
        let allocated: *mut AnyObject = msg_send![panel_class(), alloc];
        let panel: *mut AnyObject = msg_send![allocated,
            initWithContentRect: frame, styleMask: (1usize << 7), backing: 2usize, defer: false];
        assert!(!panel.is_null(), "menu-bar panel");
        let _: () = msg_send![panel, setReleasedWhenClosed: false];
        let title: *mut AnyObject = msg_send![original, title];
        let _: () = msg_send![panel, setTitle: title];
        // Transparent: the popover material and its rounded corners come from the content view.
        let _: () = msg_send![panel, setOpaque: false];
        let clear: *mut AnyObject = msg_send![class!(NSColor), clearColor];
        let _: () = msg_send![panel, setBackgroundColor: clear];
        let _: () = msg_send![panel, setHasShadow: true];
        let _: () = msg_send![panel, setLevel: 25isize];
        let _: () = msg_send![panel, setHidesOnDeactivate: false];
        let _: () = msg_send![panel, setMovable: false];
        let _: () = msg_send![panel, setCollectionBehavior: crate::overlay::OVERLAY_COLLECTION_BEHAVIOR];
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
        PANEL.store(panel as usize, Ordering::Relaxed);
    }
    #[cfg(not(target_os = "macos"))]
    let _ = window;
    Ok(())
}

#[cfg(target_os = "macos")]
fn panel() -> *mut objc2::runtime::AnyObject {
    PANEL.load(Ordering::Relaxed) as *mut objc2::runtime::AnyObject
}

pub fn toggle(app: &tauri::AppHandle) {
    let app = app.clone();
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        let Some(window) = handle.get_webview_window("history") else {
            return;
        };
        #[cfg(target_os = "macos")]
        unsafe {
            use objc2::{msg_send, runtime::AnyObject};
            let panel = panel();
            let visible: bool = msg_send![panel, isVisible];
            if visible {
                let _: () = msg_send![panel, orderOut: std::ptr::null_mut::<AnyObject>()];
                return;
            }
            // A click on the icon ends the panel's key status before this handler runs.
            // Treat that as the close, and ignore the click that caused it.
            if DISMISSED.lock().ok().is_some_and(|dismissed| dismissed.is_some_and(|time| time.elapsed() < Duration::from_millis(300))) {
                return;
            }
            place(panel);
            if let Ok(mut shown) = SHOWN.lock() {
                *shown = Some(Instant::now());
            }
            let _ = window.emit("history-opened", ());
            // A non-activating panel becomes key without activating Operator, so macOS stays on
            // the current Space, a full-screen one included.
            let _: () = msg_send![panel, makeKeyAndOrderFront: std::ptr::null_mut::<AnyObject>()];
            let address = panel as usize;
            let _ = window.with_webview(move |webview| {
                let panel = address as *mut AnyObject;
                let webview = webview.inner() as *mut AnyObject;
                let _: bool = msg_send![panel, makeFirstResponder: webview];
            });
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = window.emit("history-opened", ());
            let _ = window.show();
            let _ = window.set_focus();
        }
    });
}

/// Closes the panel: Escape, and opening the main window from it.
#[tauri::command]
pub fn hide_history(app: tauri::AppHandle) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        #[cfg(target_os = "macos")]
        unsafe {
            let _: () = objc2::msg_send![panel(), orderOut: std::ptr::null_mut::<objc2::runtime::AnyObject>()];
        }
        #[cfg(not(target_os = "macos"))]
        if let Some(window) = handle.get_webview_window("history") {
            let _ = window.hide();
        }
        let _ = &handle;
    });
}

#[cfg(target_os = "macos")]
fn place(native: *mut objc2::runtime::AnyObject) {
    unsafe {
        use objc2::{class, msg_send, runtime::AnyObject};
        use objc2_foundation::{NSPoint, NSRect};
        let cursor: NSPoint = msg_send![class!(NSEvent), mouseLocation];
        let screens: *mut AnyObject = msg_send![class!(NSScreen), screens];
        let count: usize = msg_send![screens, count];
        let mut selected: *mut AnyObject = msg_send![class!(NSScreen), mainScreen];
        for index in 0..count {
            let screen: *mut AnyObject = msg_send![screens, objectAtIndex: index];
            let frame: NSRect = msg_send![screen, frame];
            if cursor.x >= frame.origin.x
                && cursor.x < frame.origin.x + frame.size.width
                && cursor.y >= frame.origin.y
                && cursor.y < frame.origin.y + frame.size.height
            {
                selected = screen;
                break;
            }
        }
        if selected.is_null() {
            return;
        }
        let visible: NSRect = msg_send![selected, visibleFrame];
        let frame: NSRect = msg_send![native, frame];
        let margin = 8.0;
        let mut x = cursor.x - frame.size.width / 2.0;
        let min_x = visible.origin.x + margin;
        let max_x = visible.origin.x + visible.size.width - frame.size.width - margin;
        if max_x >= min_x {
            x = x.clamp(min_x, max_x);
        }
        let y = visible.origin.y + visible.size.height - frame.size.height - 4.0;
        let _: () = msg_send![native, setFrameOrigin: NSPoint::new(x, y)];
    }
}
