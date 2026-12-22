#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]
mod activation;
mod control;
mod origins;
mod prompt;
mod login_item;
mod navigation;
// Voice commands are part of Operator.
mod routine_planner;
mod server_account;
mod rooms;
mod voice_urls;
mod displays;
mod helper_log;
mod history;
mod keyboard;
mod escape;
mod hotkey;
mod overlay;
mod supervisor;
mod system;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    io::{BufRead, BufReader, PipeReader, PipeWriter, Read, Write},
    os::fd::AsRawFd,
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};
use tauri::tray::{MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{Emitter, Manager, State};
/// Operator keeps its existing Local API identity.
// TODO: decide the Local API product name separately from the UI.
pub const LOCAL_API_PRODUCT: &str = "Operator";
pub const PRODUCT: &str = "Operator";
struct Worker {
    child: Child,
    /// Set before a deliberate stop (restart): no "exited" event then.
    quiet: Arc<AtomicBool>,
}
/// Helper processes by slot: "native" (operator-native: microphone, paste, commands) and
/// "speech" (operator-stt: Whisper on MLX).
struct Workers(Mutex<HashMap<String, Worker>>);
/// Recorded audio, operator-native → operator-stt. Each helper gets one end of its own pipe as
/// fd 3; a relay thread copies whole frames from operator-native's pipe to the current speech
/// worker's (see native/Sources/OperatorNative/AudioStream.swift for the frame format). A new
/// speech worker gets a new pipe, and operator-native is asked to replay the audio it keeps.
#[derive(Default)]
struct AudioSink(Mutex<Option<PipeWriter>>);
/// Frames carry at most this many samples (operator-native sends 8,000).
const MAX_FRAME_SAMPLES: usize = 1 << 20;
/// Makes `fd` the child's fd 3.
fn pass_fd(command: &mut Command, fd: i32) {
    use std::os::unix::process::CommandExt;
    extern "C" {
        fn dup2(from: i32, to: i32) -> i32;
        fn fcntl(fd: i32, cmd: i32, ...) -> i32;
    }
    const F_SETFD: i32 = 2;
    // Runs between fork and exec: only async-signal-safe calls. dup2 clears close-on-exec on
    // the copy; if the pipe already is fd 3, clear the flag directly.
    unsafe {
        command.pre_exec(move || {
            let ok = if fd == 3 { fcntl(3, F_SETFD, 0) != -1 } else { dup2(fd, 3) != -1 };
            if ok { Ok(()) } else { Err(std::io::Error::last_os_error()) }
        });
    }
}
/// Copies frames from operator-native's audio pipe to the speech worker's, whole frames only.
fn relay_audio(app: tauri::AppHandle, mut from: PipeReader) {
    let mut frame = Vec::new();
    loop {
        frame.clear();
        let mut head = [0u8; 2];
        if from.read_exact(&mut head).is_err() {
            return;
        }
        let mut rest = vec![0u8; head[1] as usize + 8];
        if from.read_exact(&mut rest).is_err() {
            return;
        }
        let count = u32::from_le_bytes(rest[rest.len() - 4..].try_into().unwrap()) as usize;
        if count > MAX_FRAME_SAMPLES {
            let _ = app.emit("worker", json!({"type":"log","engine":"native","message":format!("Bad audio frame ({count} samples); audio relay stopped.")}));
            return;
        }
        let mut samples = vec![0u8; count * 2];
        if from.read_exact(&mut samples).is_err() {
            return;
        }
        frame.extend_from_slice(&head);
        frame.extend_from_slice(&rest);
        frame.extend_from_slice(&samples);
        let sink = app.state::<AudioSink>();
        let Ok(mut writer) = sink.0.lock() else { return };
        // No speech worker, or it exited: operator-native keeps the audio and replays it later.
        if writer.as_mut().is_some_and(|w| w.write_all(&frame).is_err()) {
            *writer = None;
        }
    }
}
fn launch(app: &tauri::AppHandle, engine: &str) -> Result<Worker, String> {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .to_path_buf();
    let resource = app.path().resource_dir().map_err(|e| e.to_string())?;
    let data = app.path().app_data_dir().map_err(|e| e.to_string())?;
    std::fs::create_dir_all(&data).map_err(|e| e.to_string())?;
    let bundled = !cfg!(debug_assertions);
    let mut command = if engine == "native" {
        let binary = if bundled { resource.join("operator-native") } else { root.join("src-tauri/binaries/operator-native") };
        let mut c = Command::new(binary);
        c.arg(&data);
        c
    } else {
        // mlx.metallib sits next to the binary; the word lists and cleanup rules in speech/.
        let binary = if bundled { resource.join("operator-stt") } else { root.join("src-tauri/binaries/operator-stt") };
        let resources = if cfg!(debug_assertions) { root.join("whisper/Resources") } else { resource.join("speech") };
        let mut c = Command::new(binary);
        // The model download server is fixed at build time (MODEL_BASE_URL, build.rs); an
        // inherited value never replaces it. Downloads are checked against the bundled hashes.
        c.arg(&data).env("OPERATOR_SPEECH_RESOURCES", resources).env("OPERATOR_MODEL_BASE_URL", env!("OPERATOR_MODEL_BASE_URL"));
        c
    };
    let (audio_reader, audio_writer) = std::io::pipe().map_err(|e| e.to_string())?;
    pass_fd(&mut command, if engine == "native" { audio_writer.as_raw_fd() } else { audio_reader.as_raw_fd() });
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("{} could not start its {} ({e}). Reinstall {}.", PRODUCT, if engine == "native" { "audio helper" } else { "speech engine" }, PRODUCT))?;
    // Keep only this side's end of the audio pipe.
    if engine == "native" {
        drop(audio_writer);
        let handle = app.clone();
        std::thread::spawn(move || relay_audio(handle, audio_reader));
    } else {
        drop(audio_reader);
        *app.state::<AudioSink>().0.lock().map_err(|e| e.to_string())? = Some(audio_writer);
    }
    let quiet = Arc::new(AtomicBool::new(false));
    let stopped = quiet.clone();
    let output = child.stdout.take().unwrap();
    let errors = child.stderr.take().unwrap();
    let handle = app.clone();
    let name = engine.to_string();
    std::thread::spawn(move || {
        for line in BufReader::new(output).lines().map_while(Result::ok) {
            if let Ok(mut event) = serde_json::from_str::<Value>(&line) {
                event["engine"] = json!(name);
                if name == "native" && (event["type"] == "feedback" || event["type"] == "level")
                    || event["type"] == "streamText"
                {
                    overlay::receive(&handle, &event);
                    // Meter levels arrive every 20 ms while recording. They reach the overlay
                    // and the status card as "overlay-state"; the main webview's worker
                    // listener would only re-render for them.
                    if event["type"] == "level" {
                        continue;
                    }
                }
                if event["type"] == "navigationPositioned" {
                    let _ = handle.emit("navigation-result", &event);
                    continue;
                }
                if event["type"] == "submitKey" {
                    // The pasted dictation is in the field: press Return (finished with Return).
                    let event = match keyboard::return_key() {
                        Ok(()) => json!({"type":"submitted","engine":"native","requestId":event["requestId"]}),
                        Err(message) => json!({"type":"log","engine":"native","message":message}),
                    };
                    let _ = handle.emit("worker", event);
                    continue;
                }
                if event["type"] == "pasteKey" {
                    let result = keyboard::paste_key();
                    // Keep the transcript on the clipboard when dispatch fails.
                    // Only a successful acknowledgement permits restoration.
                    let _ = send(handle.clone(), handle.state::<Workers>(), "native".into(),
                        json!({"action":"pasteResult","requestId":event["requestId"],"dispatched":result.is_ok()}));
                    let event = match result {
                        Ok(()) => {
                            json!({"type":"pasted","engine":"native","requestId":event["requestId"]})
                        }
                        Err(message) => {
                            json!({"type":"error","engine":"native","message":format!("{message} Transcript copied to your clipboard."),"requestId":event["requestId"]})
                        }
                    };
                    let _ = handle.emit("worker", event);
                    continue;
                }
                let _ = handle.emit("worker", event);
            }
        }
        if stopped.load(Ordering::SeqCst) {
            return;
        }
        overlay::receive(&handle, &json!({"type":"feedback","state":"error"}));
        unexpected_exit(&handle, &name);
    });
    let handle = app.clone();
    let name = engine.to_string();
    std::thread::spawn(move || {
        for line in BufReader::new(errors).lines().map_while(Result::ok) {
            let line = line.chars().take(700).collect::<String>();
            helper_log::append(&data, &name, &line);
            let _ = handle.emit("worker",json!({"type":"log","engine":name,"message":line}));
        }
    });
    Ok(Worker { child, quiet })
}
/// A helper stopped on its own (or could not start again): restart it after a backoff, or give up.
fn unexpected_exit(app: &tauri::AppHandle, engine: &str) {
    let decision = app.state::<supervisor::Supervisor>().with(engine, |slot| slot.exited(std::time::Instant::now()));
    let restarting = matches!(decision, supervisor::Decision::Restart(_));
    if let Ok(data) = app.path().app_data_dir() {
        helper_log::append(&data, engine, if restarting { "stopped unexpectedly; restarting" } else { "stopped unexpectedly; gave up" });
    }
    let _ = app.emit("worker", json!({"engine":engine,"type":"exited","restarting":restarting}));
    match decision {
        supervisor::Decision::Restart(delay) => {
            let (app, engine) = (app.clone(), engine.to_string());
            std::thread::spawn(move || {
                std::thread::sleep(delay);
                respawn(&app, &engine);
            });
        }
        supervisor::Decision::GiveUp => {
            let _ = app.emit("worker", json!({"engine":engine,"type":"workerFailed","message":supervisor::failure_message(engine)}));
        }
    }
}
/// Starts `engine` again unless something else already did, then tells React (which reloads
/// the model after a speech worker restart).
fn respawn(app: &tauri::AppHandle, engine: &str) {
    let started = {
        let workers = app.state::<Workers>();
        let Ok(mut children) = workers.0.lock() else { return };
        let dead = match children.get_mut(engine) {
            Some(worker) => worker.child.try_wait().ok().flatten().is_some(),
            // Removed on purpose meanwhile (restart): the next command starts it.
            None => false,
        };
        if dead { start_worker(app, &mut children, engine) } else { Ok(()) }
    };
    app.state::<supervisor::Supervisor>().with(engine, |slot| slot.restarting = false);
    match started {
        Ok(()) => { let _ = app.emit("worker", json!({"engine":engine,"type":"restarted"})); }
        Err(message) => {
            let _ = app.emit("worker", json!({"type":"log","engine":engine,"message":message}));
            unexpected_exit(app, engine);
        }
    }
}
/// Launches `engine` into its slot. A new speech worker has no audio yet: operator-native sends
/// the recordings it keeps again. A new operator-native gets a new audio pipe (see `launch`).
fn start_worker(app: &tauri::AppHandle, children: &mut HashMap<String, Worker>, engine: &str) -> Result<(), String> {
    children.insert(engine.to_string(), launch(app, engine)?);
    if engine == "speech" {
        if let Some(native) = children.get_mut("native").and_then(|w| w.child.stdin.as_mut()) {
            let _ = writeln!(native, "{}", json!({"action":"replayAudio"})).and_then(|_| native.flush());
        }
    }
    Ok(())
}
/// Retry after the supervisor gave up: forget the earlier stops and start the helper.
#[tauri::command]
fn retry_worker(app: tauri::AppHandle, engine: String) -> Result<(), String> {
    if engine != "native" && engine != "speech" {
        return Err("Unknown engine".into());
    }
    app.state::<supervisor::Supervisor>().with(&engine, |slot| slot.reset());
    {
        let workers = app.state::<Workers>();
        let mut children = workers.0.lock().map_err(|e| e.to_string())?;
        let running = match children.get_mut(&engine) {
            Some(worker) => worker.child.try_wait().map_err(|e| e.to_string())?.is_none(),
            None => false,
        };
        if !running { start_worker(&app, &mut children, &engine)?; }
    }
    let _ = app.emit("worker", json!({"engine":engine,"type":"restarted"}));
    Ok(())
}
#[tauri::command]
fn send(
    app: tauri::AppHandle,
    workers: State<Workers>,
    engine: String,
    command: Value,
) -> Result<(), String> {
    if engine != "native" && engine != "speech" {
        return Err("Unknown engine".into());
    }
    let mut children = workers.0.lock().map_err(|e| e.to_string())?;
    let restart = match children.get_mut(&engine) {
        Some(worker) => worker.child.try_wait().map_err(|e| e.to_string())?.is_some(),
        None => true,
    };
    if restart {
        // After the supervisor gave up, only Retry starts the helper again. During its backoff a
        // command starts it at once (the scheduled restart then finds it running), so no command
        // fails just because a restart is pending; a crash loop still ends after four stops.
        if app.state::<supervisor::Supervisor>().with(&engine, |slot| slot.failed) {
            return Err(supervisor::failure_message(&engine));
        }
        start_worker(&app, &mut children, &engine)?;
    }
    let input = children
        .get_mut(&engine)
        .unwrap()
        .child
        .stdin
        .as_mut()
        .ok_or("The helper is not running. Try again.")?;
    writeln!(input, "{}", command)
        .and_then(|_| input.flush())
        .map_err(|e| e.to_string())
}
/// Stops a helper on purpose (cancelled transcription); the next command starts it again.
#[tauri::command]
fn restart(workers: State<Workers>, engine: String) -> Result<(), String> {
    if let Some(mut worker) = workers.0.lock().map_err(|e| e.to_string())?.remove(&engine) {
        worker.quiet.store(true, Ordering::SeqCst);
        let _ = worker.child.kill();
        let _ = worker.child.wait();
    }
    Ok(())
}
#[tauri::command]
fn show_main(app: tauri::AppHandle, settings: Option<bool>) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.show();
        let _ = window.set_focus();
        // The panel's "Settings…" item opens the main window on its Settings view.
        if settings == Some(true) { let _ = window.emit("open-settings", ()); }
    }
    history::hide_history(app);
}
#[tauri::command]
fn quit_app(app: tauri::AppHandle) {
    app.exit(0);
}
#[tauri::command]
fn keyboard_status() -> Value {
    keyboard::status()
}
#[tauri::command]
fn request_keyboard_permissions() {
    keyboard::request()
}
fn main() {
    tauri::Builder::default()
        .manage(control::Control::default())
        .manage(overlay::Overlay::default())
        .manage(Workers(Mutex::new(HashMap::new())))
        .manage(supervisor::Supervisor::default())
        .manage(AudioSink::default())
        .manage(Mutex::new(escape::EscapeShortcut::default()))
        .setup(|app| {
            overlay::setup(app.handle())?;
            history::setup(app.handle())?;
            keyboard::start(app.handle().clone());
            control::start(app.handle().clone());
            // No status-item menu. AppKit would open that menu on every left click
            // and hide the transcription panel. Open and Quit live in the panel.
            let tray = include_bytes!("../icons/tray.png");

            TrayIconBuilder::new()
                .icon(tauri::image::Image::from_bytes(tray)?)
                .icon_as_template(true)
                .tooltip(format!("{PRODUCT} · Local voice"))
                .on_tray_icon_event(|tray, event| {
                    if matches!(
                        event,
                        TrayIconEvent::Click {
                            button_state: MouseButtonState::Up,
                            ..
                        }
                    ) {
                        history::toggle(tray.app_handle());
                    }
                })
                .build(app)?;
            Ok(())
        })
        .on_window_event(|window, event| match event {
            tauri::WindowEvent::CloseRequested { api, .. } => {
                api.prevent_close();
                let _ = window.hide();
            }
            _ => {}
        })
        .invoke_handler(tauri::generate_handler![
            activation::set_activation,
            history::hide_history,
            navigation::routine_inventory,
            navigation::routine_app_icon,
            navigation::installed_apps,
            routine_planner::plan_routine,
            server_account::server_sign_in_start,
            server_account::server_sign_in_poll,
            server_account::server_token,
            server_account::server_sign_out,
            server_account::server_dictionary,
            server_account::server_transcript,
            navigation::open_navigation_app,
            rooms::switch_room,
            voice_urls::url_candidates,
            send,
            restart,
            retry_worker,
            keyboard_status,
            keyboard::set_shortcut,
            keyboard::record_shortcut,
            system::system_info,
            system::open_privacy_settings,
            system::build_info,
            system::open_about_link,
            system::export_dictionary,
            request_keyboard_permissions,
            show_main,
            quit_app,
            overlay::overlay_snapshot,
            login_item::login_item_status,
            login_item::set_login_item,
            control::control_status,
            control::set_control_port,
            control::control_origins,
            control::add_control_origin,
            control::remove_control_origin,
            control::set_control_ask,
            control::set_control_enabled,
            control::publish_status,
            control::control_reply
        ])
        .build(tauri::generate_context!())
        .expect("Unable to build Operator")
        .run(|app, event| {
            if matches!(event, tauri::RunEvent::Exit) {
                let workers = app.state::<Workers>();
                if let Ok(mut children) = workers.0.lock() {
                    for worker in children.values_mut() {
                        // A deliberate stop: no "exited" event and no supervised restart while
                        // Operator quits.
                        worker.quiet.store(true, Ordering::SeqCst);
                        let _ = worker.child.kill();
                        let _ = worker.child.wait();
                    }
                };
            }
        });
}
