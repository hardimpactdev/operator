//! Facts for first-run setup: Apple silicon, memory, and macOS privacy settings to open.
use serde_json::{json, Value};

fn sysctl_u64(name: &str) -> Option<u64> {
    extern "C" {
        fn sysctlbyname(name: *const std::ffi::c_char, old: *mut std::ffi::c_void, len: *mut usize, new: *const std::ffi::c_void, newlen: usize) -> i32;
    }
    let name = std::ffi::CString::new(name).ok()?;
    let mut value = [0u8; 8];
    let mut len = value.len();
    let ok = unsafe { sysctlbyname(name.as_ptr(), value.as_mut_ptr().cast(), &mut len, std::ptr::null(), 0) } == 0;
    match (ok, len) {
        (true, 8) => Some(u64::from_ne_bytes(value)),
        (true, 4) => Some(u32::from_ne_bytes(value[..4].try_into().ok()?) as u64),
        _ => None,
    }
}

/// `appleSilicon`: an M-series Mac (also true for an Intel build under Rosetta, which `translated` shows).
#[tauri::command]
pub fn system_info() -> Value {
    json!({
        "appleSilicon": sysctl_u64("hw.optional.arm64") == Some(1),
        "translated": sysctl_u64("sysctl.proc_translated") == Some(1),
        "memoryBytes": sysctl_u64("hw.memsize"),
    })
}

/// Settings → About: version, commit and date of this build, and which product it is.
#[tauri::command]
pub fn build_info(app: tauri::AppHandle) -> Value {
    json!({
        "product": crate::PRODUCT,
        "version": app.package_info().version.to_string(),
        "commit": env!("OPERATOR_COMMIT"),
        "date": env!("OPERATOR_BUILD_DATE"),
    })
}

/// Runs `/usr/bin/open` and waits for it. The commands that use it are `async`: the wait
/// (LaunchServices may first have to start System Settings or the browser) must not block the
/// main thread, where Tauri runs plain commands.
fn open(args: &[&str], failure: &str) -> Result<(), String> {
    std::process::Command::new("/usr/bin/open")
        .args(args)
        .status()
        .map_err(|e| e.to_string())
        .and_then(|status| if status.success() { Ok(()) } else { Err(failure.into()) })
}

const REPOSITORY_URL: &str = "https://github.com/nckrtl/operator";

/// Settings → About's links: only these fixed addresses.
#[tauri::command(async)]
pub fn open_about_link(link: String) -> Result<(), String> {
    let url = match link.as_str() {
        "source" => REPOSITORY_URL.to_owned(),
        "issues" => format!("{REPOSITORY_URL}/issues"),
        _ => return Err("Unknown link".into()),
    };
    open(&[&url], "The link did not open")
}

/// Opens one of the privacy panes setup points to. Only these fixed addresses.
#[tauri::command(async)]
pub fn open_privacy_settings(pane: String) -> Result<(), String> {
    let anchor = match pane.as_str() {
        "microphone" => "Privacy_Microphone",
        "accessibility" => "Privacy_Accessibility",
        "inputMonitoring" => "Privacy_ListenEvent",
        _ => return Err("Unknown settings pane".into()),
    };
    open(&[&format!("x-apple.systempreferences:com.apple.preference.security?{anchor}")], "System Settings did not open")
}

#[cfg(test)]
mod tests {
    #[test]
    fn reads_this_mac() {
        let info = super::system_info();
        assert!(info["memoryBytes"].as_u64().unwrap() >= 4 << 30);
        assert_eq!(info["appleSilicon"], cfg!(target_arch = "aarch64"));
        assert!(super::open_privacy_settings("files".into()).is_err());
    }
}

/// Dictionary → Export: writes the file the UI built (`dictionaryFile` in src/dictionary.ts) to
/// ~/Downloads as "<product> Dictionary.json" (" 2", " 3", … when the name is taken; never
/// overwrites) and shows it in Finder. Main window only. Returns the path. `async`: off the main
/// thread (file write, Finder).
#[tauri::command(async)]
pub fn export_dictionary(window: tauri::Window, contents: String) -> Result<String, String> {
    if window.label() != "main" { return Err("Available only in the main window".into()); }
    let home = std::env::var_os("HOME").ok_or("No home folder")?;
    let downloads = std::path::Path::new(&home).join("Downloads");
    let path = write_new(&downloads, &format!("{} Dictionary", crate::PRODUCT), contents.as_bytes())
        .map_err(|e| format!("Could not save the dictionary in Downloads ({e})."))?;
    let path = path.to_string_lossy().into_owned();
    // Revealing it in Finder is a courtesy; the export already succeeded.
    let _ = open(&["-R", &path], "");
    Ok(path)
}

/// Creates `<dir>/<stem>.json`, or `<stem> 2.json` and so on: the first name that is free.
fn write_new(dir: &std::path::Path, stem: &str, bytes: &[u8]) -> std::io::Result<std::path::PathBuf> {
    use std::io::Write;
    std::fs::create_dir_all(dir)?;
    for n in 1..1000 {
        let name = if n == 1 { format!("{stem}.json") } else { format!("{stem} {n}.json") };
        let path = dir.join(name);
        match std::fs::OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(mut file) => { file.write_all(bytes)?; return Ok(path); }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(std::io::Error::other("too many files with this name"))
}

#[cfg(test)]
mod export_tests {
    #[test]
    fn export_never_overwrites() {
        let dir = std::env::temp_dir().join(format!("operator-export-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let first = super::write_new(&dir, "Operator Dictionary", b"a").unwrap();
        let second = super::write_new(&dir, "Operator Dictionary", b"b").unwrap();
        assert_eq!(first.file_name().unwrap(), "Operator Dictionary.json");
        assert_eq!(second.file_name().unwrap(), "Operator Dictionary 2.json");
        assert_eq!(std::fs::read(&first).unwrap(), b"a");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
