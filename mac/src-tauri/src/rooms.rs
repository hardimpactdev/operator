//! Rooms, a separate app, switches the Mac between projects. A routine's switch_room step
//! passes the spoken room words to Rooms' CLI unchanged (`rooms switch <words> --json`) and
//! returns Rooms' verified, versioned result. Fixed program and arguments, never a shell.
use serde_json::Value;
use std::{
    io::Read,
    path::PathBuf,
    process::{Command, Stdio},
    time::{Duration, Instant},
};

/// A switch places every window and may show a T3 thread (up to 20 s on its own).
const TIMEOUT: Duration = Duration::from_secs(60);

/// Room words as the routine plan allows them: 1–80 letters, digits, spaces and . ' & -,
/// starting with a letter or digit (so Rooms never reads them as an option).
pub fn valid_room(room: &str) -> Result<&str, String> {
    let ok = !room.is_empty()
        && room.chars().count() <= 80
        && room.trim() == room
        && room.chars().next().is_some_and(char::is_alphanumeric)
        && room.chars().all(|c| c.is_alphanumeric() || " .'&-".contains(c));
    if ok { Ok(room) } else { Err("Invalid room name".into()) }
}

/// Rooms' answer: `{ "version": 1, "status": "completed" | "partial" | "failed", "message", … }`.
pub fn parse_result(stdout: &str, stderr: &str) -> Result<Value, String> {
    let Ok(result) = serde_json::from_str::<Value>(stdout.trim()) else {
        let detail = if stderr.trim().is_empty() { stdout.trim() } else { stderr.trim() };
        return Err(format!("Rooms: {}", detail.chars().take(400).collect::<String>()));
    };
    if result["version"] != 1 {
        return Err("Rooms answered with an unknown result version; update Operator or Rooms".into());
    }
    if !matches!(result["status"].as_str(), Some("completed" | "partial" | "failed")) || !result["message"].is_string() {
        return Err("Rooms gave an unreadable result".into());
    }
    Ok(result)
}

fn cli() -> Result<PathBuf, String> {
    let home = std::env::var_os("HOME").ok_or("HOME is not set")?;
    let path = PathBuf::from(home).join(".local/bin/rooms");
    if path.exists() { Ok(path) } else { Err("Rooms is not installed (no ~/.local/bin/rooms)".into()) }
}

/// Rooms' rooms for routine matching (`rooms list --json`: slug, name, aliases). Empty when
/// Rooms is missing or doesn't answer; a room switch then needs the word "room".
pub fn list() -> Vec<Value> {
    let Ok((stdout, _)) = exec(&["list", "--json"], Duration::from_secs(5)) else { return vec![] };
    let rooms: Vec<Value> = serde_json::from_str(stdout.trim()).unwrap_or_default();
    rooms.into_iter().filter(|r| r["slug"].is_string() && r["name"].is_string()).map(|r| {
        let aliases: Vec<Value> = r["aliases"].as_array().map(|a| a.iter().filter(|v| v.is_string()).cloned().collect()).unwrap_or_default();
        serde_json::json!({"slug": r["slug"], "name": r["name"], "aliases": aliases})
    }).collect()
}

/// Runs the Rooms CLI with fixed arguments and returns its stdout and stderr.
fn exec(args: &[&str], timeout: Duration) -> Result<(String, String), String> {
    let mut child = Command::new(cli()?)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("Could not start Rooms: {e}"))?;
    let start = Instant::now();
    while child.try_wait().map_err(|e| e.to_string())?.is_none() {
        if start.elapsed() > timeout {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!("Rooms did not answer within {} s", timeout.as_secs()));
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let (mut stdout, mut stderr) = (String::new(), String::new());
    if let Some(mut out) = child.stdout.take() { let _ = out.read_to_string(&mut stdout); }
    if let Some(mut err) = child.stderr.take() { let _ = err.read_to_string(&mut stderr); }
    Ok((stdout, stderr))
}

fn run(room: &str) -> Result<Value, String> {
    // Rooms exits non-zero for partial and failed switches; the JSON says which.
    let (stdout, stderr) = exec(&["switch", room, "--json"], TIMEOUT)?;
    parse_result(&stdout, &stderr)
}

#[tauri::command]
pub async fn switch_room(window: tauri::Window, room: String) -> Result<Value, String> {
    if window.label() != "main" { return Err("Available only in Operator".into()); }
    valid_room(&room)?;
    tauri::async_runtime::spawn_blocking(move || run(&room)).await.map_err(|e| e.to_string())?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn room_words_are_plain_names() {
        for ok in ["dlf", "dlf leden", "d.l.f", "deep work", "r&d", "o'neil", "café"] { assert!(valid_room(ok).is_ok(), "{ok}"); }
        for bad in ["", " dlf", "dlf ", "--space", "-x", "dlf\n", "dlf; rm", "a/b", &"x".repeat(81)] { assert!(valid_room(bad).is_err(), "{bad:?}"); }
    }

    #[test]
    fn reads_rooms_results() {
        let done = parse_result(r#"{"version":1,"status":"completed","room":"dlf","message":"Entered DLF"}"#, "").unwrap();
        assert_eq!(done["status"], "completed");
        assert_eq!(parse_result(r#"{"version":1,"status":"partial","message":"Entered DLF with problems"}"#, "").unwrap()["status"], "partial");
        assert_eq!(parse_result("", "rooms: Lost the connection to Rooms.app").unwrap_err(), "Rooms: rooms: Lost the connection to Rooms.app");
        assert!(parse_result(r#"{"version":2,"status":"completed","message":"x"}"#, "").unwrap_err().contains("version"));
        assert!(parse_result(r#"{"version":1,"status":"weird","message":"x"}"#, "").is_err());
    }
}
