//! Installed apps: transcript icons, voice-command inventory, aliases and opening.
use tauri::Manager;
use serde_json::{json, Value};
use std::{path::{Path, PathBuf}, time::{Duration, Instant}, sync::Mutex};

#[derive(Clone)]
struct InstalledApp {
    id: String,
    name: String,
    // Voice commands use aliases (Operator).
    aliases: Value,
    path: PathBuf,
}
static APPS: Mutex<Option<(Instant, Vec<InstalledApp>)>> = Mutex::new(None);
fn scan(root: &Path, depth: usize, apps: &mut Vec<InstalledApp>) {
    if depth > 3 { return; }
    let Ok(entries) = std::fs::read_dir(root) else { return; };
    for entry in entries.flatten() {
        let path = entry.path();
        if entry.file_type().map(|t| t.is_symlink()).unwrap_or(true) { continue; }
        if path.extension().is_some_and(|s| s == "app") {
            let Ok(value) = plist::Value::from_file(path.join("Contents/Info.plist")) else { continue; };
            let Some(info) = value.as_dictionary() else { continue; };
            let get = |k: &str| info.get(k).and_then(|v| v.as_string()).unwrap_or("").to_string();
            let id = get("CFBundleIdentifier");
            if id.is_empty() || id.starts_with("com.nckrtl.operator") || apps.iter().any(|a| a.id == id) { continue; }
            if info.get("LSBackgroundOnly").and_then(|v| v.as_boolean()) == Some(true) { continue; }
            let mut name = get("CFBundleDisplayName");
            if name.is_empty() { name = get("CFBundleName"); }
            if name.is_empty() { name = path.file_stem().unwrap_or_default().to_string_lossy().into(); }
            apps.push(InstalledApp { aliases: app_aliases(&id), id, name, path });
        } else if path.is_dir() { scan(&path, depth + 1, apps); }
    }
}
fn installed() -> Vec<InstalledApp> {
    let mut cache = APPS.lock().unwrap();
    if let Some((time, apps)) = cache.as_ref() { if time.elapsed() < Duration::from_secs(300) { return apps.clone(); } }
    let mut apps = vec![];
    if let Some(home) = std::env::var_os("HOME") { scan(&PathBuf::from(home).join("Applications"), 0, &mut apps); }
    scan(Path::new("/Applications"), 0, &mut apps);
    scan(Path::new("/System/Applications"), 0, &mut apps);
    apps.sort_by_key(|a| a.name.to_lowercase());
    *cache = Some((Instant::now(), apps.clone()));
    apps
}

fn app_aliases(id: &str) -> Value {
    let aliases: Value = serde_json::from_str(include_str!("app_aliases.json")).expect("valid app aliases");
    aliases.get(id).cloned().unwrap_or_else(|| json!([]))
}

/// Installed apps by ID and name, for the Dictionary's per-app words.
#[tauri::command]
pub async fn installed_apps(window: tauri::Window) -> Result<Value, String> {
    if window.label() != "main" { return Err("Unavailable window".into()); }
    let apps = tauri::async_runtime::spawn_blocking(installed).await.map_err(|e| e.to_string())?;
    Ok(Value::Array(apps.iter().map(|app| json!({"id":app.id,"name":app.name})).collect()))
}

#[tauri::command]
pub async fn routine_inventory(window: tauri::Window, refresh: Option<bool>) -> Result<Value, String> {
    // The menu-bar panel ("history") shows the command history too, and its Fix match needs the list.
    if !["main", "history"].contains(&window.label()) { return Err("Available only in Operator".into()); }
    // Sync now: rescan app folders instead of using the five-minute cache.
    if refresh == Some(true) { *APPS.lock().map_err(|e| e.to_string())? = None; }
    let apps = tauri::async_runtime::spawn_blocking(installed).await.map_err(|e|e.to_string())?;
    let displays = crate::displays::connected(window.app_handle().clone()).await?;
    // Frames are AppKit points (y grows upward); commands name displays by name, role or side.
    let displays: Vec<Value> = displays.iter().map(|d| json!({"id":d.id,"name":d.name,"contains_pointer":d.contains_pointer,"primary":d.primary,"builtin":d.builtin,"x":d.x,"y":d.y,"width":d.width,"height":d.height})).collect();
    let apps: Vec<Value> = apps.iter().map(|app| {
        let version = plist::Value::from_file(app.path.join("Contents/Info.plist")).ok().and_then(|v| v.as_dictionary().and_then(|d| d.get("CFBundleShortVersionString")).and_then(|v| v.as_string()).map(str::to_owned));
        json!({"id":app.id,"name":app.name,"aliases":app.aliases,"version":version})
    }).collect();
    let rooms = tauri::async_runtime::spawn_blocking(crate::rooms::list).await.unwrap_or_default();
    Ok(json!({"apps":apps,"displays":displays,"rooms":rooms}))
}

/// Several apps can share one bundle ID (TinyWeb site wrappers such as X.app and
/// Orbit.app). Opening by path would switch to whichever copy the inventory kept,
/// so a frontmost instance with that ID already satisfies activation.
fn frontmost_shared_instance(handle: &tauri::AppHandle, app_id: &str) -> bool {
    let (tx, rx) = std::sync::mpsc::channel();
    let id = app_id.to_string();
    if handle.run_on_main_thread(move || {
        use objc2::{class, msg_send, runtime::AnyObject};
        use objc2_foundation::NSString;
        let shared = unsafe {
            let workspace: *mut AnyObject = msg_send![class!(NSWorkspace), sharedWorkspace];
            let front: *mut AnyObject = msg_send![workspace, frontmostApplication];
            let front_id: *mut NSString = if front.is_null() { std::ptr::null_mut() } else { msg_send![front, bundleIdentifier] };
            let running: *mut AnyObject = msg_send![class!(NSRunningApplication), runningApplicationsWithBundleIdentifier:&*NSString::from_str(&id)];
            let count: usize = if running.is_null() { 0 } else { msg_send![running, count] };
            !front_id.is_null() && (&*front_id).to_string() == id && count > 1
        };
        let _ = tx.send(shared);
    }).is_err() { return false; }
    rx.recv_timeout(Duration::from_millis(500)).unwrap_or(false)
}

#[tauri::command]
pub async fn open_navigation_app(window: tauri::Window, app_id: String) -> Result<(), String> {
    if window.label() != "main" { return Err("Available only in Operator.".into()); }
    let handle = window.app_handle().clone();
    tauri::async_runtime::spawn_blocking(move || {
        if frontmost_shared_instance(&handle, &app_id) { return Ok(()); }
        let app = installed().into_iter().find(|a| a.id == app_id).ok_or("App is no longer installed")?;
        let output = std::process::Command::new("/usr/bin/open").arg(&app.path).output().map_err(|_| "Could not dispatch app launch".to_string())?;
        if output.status.success() { Ok(()) } else { Err(format!("App launch failed: {}", String::from_utf8_lossy(&output.stderr).chars().take(400).collect::<String>().trim())) }
    }).await.map_err(|_| "Could not open app".to_string())?
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test] fn aliases_are_scoped_to_the_known_installed_bundle() {
        assert!(app_aliases("com.t3tools.t3code").as_array().unwrap().contains(&json!("D3")));
        assert!(app_aliases("com.nckrtl.conn").as_array().unwrap().contains(&json!("D3")));
        assert_eq!(app_aliases("unknown"), json!([]));
    }
}

static APP_ICONS: Mutex<Option<std::collections::HashMap<String, Value>>> = Mutex::new(None);
#[tauri::command]
pub async fn routine_app_icon(window: tauri::Window, app_id: String) -> Result<Value, String> {
    if !["main", "history"].contains(&window.label()) { return Err("Unavailable window".into()); }
    if let Some(icon) = APP_ICONS.lock().map_err(|e| e.to_string())?.as_ref().and_then(|icons| icons.get(&app_id)).cloned() { return Ok(icon); }
    let handle = window.app_handle().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let app = installed().into_iter().find(|app| app.id == app_id).ok_or("App unavailable")?;
        let (tx, rx) = std::sync::mpsc::channel();
        handle.run_on_main_thread(move || {
            use objc2::{class, msg_send, runtime::AnyObject};
            use objc2_foundation::{NSString, NSSize, NSPoint, NSRect};
            let result = unsafe {
                let workspace: *mut AnyObject = msg_send![class!(NSWorkspace), sharedWorkspace];
                let path = NSString::from_str(&app.path.to_string_lossy());
                let icon: *mut AnyObject = msg_send![workspace, iconForFile:&*path];
                // Rasterize only the 32-point icon used by the UI. Exporting the
                // original image encodes every large icon representation.
                let size = NSSize { width: 32.0, height: 32.0 };
                let small: *mut AnyObject = msg_send![class!(NSImage), alloc];
                let small: *mut AnyObject = msg_send![small, initWithSize:size];
                let _: () = msg_send![small, lockFocus];
                let rect = NSRect { origin:NSPoint{x:0.0,y:0.0}, size };
                let zero = NSRect { origin:NSPoint{x:0.0,y:0.0}, size:NSSize{width:0.0,height:0.0} };
                let _: () = msg_send![icon, drawInRect:rect, fromRect:zero, operation:2usize, fraction:1.0f64];
                let _: () = msg_send![small, unlockFocus];
                let data: *mut AnyObject = msg_send![small, TIFFRepresentation];
                let bitmap: *mut AnyObject = msg_send![class!(NSBitmapImageRep), imageRepWithData:data];
                let props: *mut AnyObject = msg_send![class!(NSDictionary), dictionary];
                let png: *mut AnyObject = msg_send![bitmap, representationUsingType:4usize, properties:props];
                let _: () = msg_send![small, release];
                if png.is_null() { json!({"name":app.name}) } else {
                    let encoded: *mut NSString = msg_send![png, base64EncodedStringWithOptions:0usize];
                    if encoded.is_null() { json!({"name":app.name}) }
                    else { json!({"name":app.name,"url":format!("data:image/png;base64,{}",(&*encoded).to_string())}) }
                }
            };
            if let Ok(mut icons) = APP_ICONS.lock() {
                let icons = icons.get_or_insert_with(std::collections::HashMap::new);
                if icons.len() < 256 { icons.insert(app.id.clone(), result.clone()); }
            }
            let _ = tx.send(result);
        }).map_err(|e| e.to_string())?;
        rx.recv_timeout(Duration::from_secs(3)).map_err(|e| e.to_string())
    }).await.map_err(|e| e.to_string())?
}
