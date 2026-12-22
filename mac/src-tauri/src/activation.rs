//! Hotkey fast path: the event tap sends `record` to the native helper itself, so the
//! microphone opens without a round trip through the webview. React publishes whether it
//! would accept a new recording and the settings `record` needs; the gesture event then
//! carries the request ID, and React adopts that recording (or cancels it by ID).
use serde_json::{json, Value};
use std::sync::{
    atomic::{AtomicU64, Ordering},
    Mutex,
};
use std::time::{SystemTime, UNIX_EPOCH};
use tauri::{Emitter, Manager};

static SNAPSHOT: Mutex<Option<Value>> = Mutex::new(None);
static SEQUENCE: AtomicU64 = AtomicU64::new(0);

/// Milliseconds since the Unix epoch; the helper uses the same clock for its timing.
pub fn now_ms() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64() * 1000.0).unwrap_or(0.0)
}

#[tauri::command]
pub fn set_activation(snapshot: Value) {
    if let Ok(mut current) = SNAPSHOT.lock() {
        *current = Some(snapshot);
    }
}

/// The `record` command for a gesture, or None when React would not start one. Marks the
/// snapshot busy so a second gesture before React's next snapshot cannot start another.
fn plan(snapshot: &mut Value, gesture: &str, at: f64, request_id: &str) -> Option<Value> {
    let navigate = match gesture {
        "double" | "holdStart" | "toggle" => false,
        // The command chord selects command mode.
        "command" => true,
        _ => return None,
    };
    if snapshot["armable"] != true || (navigate && snapshot["voiceCommands"] != true) {
        return None;
    }
    snapshot["armable"] = json!(false);
    Some(json!({
        "action": "record",
        "source": "hotkey",
        "gestureAt": at,
        "requestId": request_id,
        "sounds": snapshot["sounds"].as_bool().unwrap_or(true),
        "microphone": snapshot["microphone"].as_str().unwrap_or(""),
        "screenContext": snapshot["screenContext"] == true,
        "pauseTranscription": snapshot["pauseTranscription"] == true && !navigate,
    }))
}

/// Starts recording for a hotkey gesture. Returns the request ID React must adopt, or None
/// to leave the gesture to React. Runs in the event tap, so the write happens on a thread.
pub fn begin(app: &tauri::AppHandle, gesture: &str, at: f64) -> Option<String> {
    let request_id = format!("hotkey-{}-{}", at as u64, SEQUENCE.fetch_add(1, Ordering::Relaxed));
    let command = plan(SNAPSHOT.lock().ok()?.as_mut()?, gesture, at, &request_id)?;
    let handle = app.clone();
    let id = request_id.clone();
    std::thread::spawn(move || {
        if let Err(message) = crate::send(handle.clone(), handle.state::<crate::Workers>(), "native".into(), command) {
            let _ = handle.emit("worker", json!({"type":"error","engine":"native","message":message,"requestId":id}));
        }
    });
    Some(request_id)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn snapshot() -> Value {
        json!({"armable":true,"voiceCommands":true,"sounds":false,"microphone":"mic-1","screenContext":true,"pauseTranscription":true})
    }

    #[test]
    fn double_tap_records_with_the_published_settings() {
        let mut s = snapshot();
        let command = plan(&mut s, "double", 12.5, "id-1").unwrap();
        assert_eq!(command["action"], "record");
        assert_eq!(command["requestId"], "id-1");
        assert_eq!(command["gestureAt"], 12.5);
        assert_eq!(command["sounds"], false);
        assert_eq!(command["microphone"], "mic-1");
        assert_eq!(command["screenContext"], true);
        assert_eq!(command["pauseTranscription"], true);
    }

    #[test]
    fn command_mode_never_uses_pause_transcription() {
        let command = plan(&mut snapshot(), "command", 1.0, "id").unwrap();
        assert_eq!(command["pauseTranscription"], false);
    }

    #[test]
    fn only_one_start_until_react_publishes_again() {
        let mut s = snapshot();
        assert!(plan(&mut s, "double", 1.0, "a").is_some());
        assert!(plan(&mut s, "double", 2.0, "b").is_none());
    }

    #[test]
    fn a_hold_records_like_a_double_tap() {
        let command = plan(&mut snapshot(), "holdStart", 3.0, "id-hold").unwrap();
        assert_eq!(command["requestId"], "id-hold");
        assert_eq!(command["pauseTranscription"], true);
        for gesture in ["holdEnd", "holdCancel"] { assert!(plan(&mut snapshot(), gesture, 1.0, "id").is_none()); }
    }

    #[test]
    fn a_key_combination_starts_like_a_double_tap_and_react_finishes() {
        let command = plan(&mut snapshot(), "toggle", 4.0, "id-toggle").unwrap();
        assert_eq!(command["requestId"], "id-toggle");
        assert_eq!(command["pauseTranscription"], true);
        // While recording React's snapshot is not armable: the toggle goes to React, which finishes.
        let mut busy = snapshot();
        busy["armable"] = json!(false);
        assert!(plan(&mut busy, "toggle", 5.0, "id").is_none());
    }

    #[test]
    fn leaves_other_gestures_and_busy_states_to_react() {
        assert!(plan(&mut snapshot(), "single", 1.0, "id").is_none());
        assert!(plan(&mut snapshot(), "escape", 1.0, "id").is_none());
        let mut busy = snapshot();
        busy["armable"] = json!(false);
        assert!(plan(&mut busy, "double", 1.0, "id").is_none());
        let mut no_commands = snapshot();
        no_commands["voiceCommands"] = json!(false);
        assert!(plan(&mut no_commands, "command", 1.0, "id").is_none());
        assert!(plan(&mut no_commands, "double", 1.0, "id").is_some());
        // Enabling commands accepts the chord.
        assert!(plan(&mut snapshot(), "command", 1.0, "id").is_some());
    }
}
