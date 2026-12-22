use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    net::SocketAddr,
    sync::{
        atomic::{AtomicBool, AtomicU16, AtomicU64, AtomicUsize, Ordering},
        mpsc, Arc, Mutex, PoisonError,
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use crate::origins::{Gate, Origin};
use tauri::{Emitter, Manager, State};
use tiny_http::{Header, Method, Request, Response, Server};

/// Operator listens on 12321 by default.
pub const PORT: u16 = 12321;
#[derive(Default)]
pub struct Control {
    lifecycle: Mutex<Option<Listener>>,
    snapshot: Mutex<Value>,
    error: Mutex<Option<String>>,
    pending: Mutex<HashMap<String, mpsc::Sender<Value>>>,
    sequence: AtomicU64,
    requests: AtomicUsize,
    /// Requests without an Origin header must carry it (see `authorized`). Stored in control.json.
    token: Mutex<String>,
    /// Browser requests: the allowed websites, the prompt and recent activity.
    gate: Arc<Gate>,
    /// The saved `enabled` value, and one control.json writer at a time.
    enabled: AtomicBool,
    write: Mutex<()>,
    /// The port Settings chose (control.json `port`); 0 means the product's default, `PORT`.
    port: AtomicU16,
}
impl Control {
    pub fn port(&self) -> u16 {
        match self.port.load(Ordering::Acquire) { 0 => PORT, port => port }
    }
}
/// Ports Settings accepts: not the privileged ones below 1024.
pub fn valid_port(port: u16) -> bool { port >= 1024 }
/// The running server: its socket (so turning the API off can end the blocking receive) and
/// the thread that receives.
struct Listener {
    socket: Arc<Socket>,
    thread: std::thread::JoinHandle<()>,
}
#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct Options {
    paste: Option<bool>,
}

#[tauri::command]
pub fn control_status(control: State<Control>) -> Value {
    json!({"url":format!("http://127.0.0.1:{}", control.port()), "port":control.port(), "defaultPort":PORT, "enabled":control.lifecycle.lock().unwrap().is_some(), "error":*control.error.lock().unwrap()})
}
/// Settings → Local API: allowed websites, the ask switch and recent activity.
#[tauri::command]
pub fn control_origins(control: State<Control>) -> Value {
    control.gate.overview()
}
#[tauri::command]
pub fn add_control_origin(control: State<Control>, entry: String) -> Result<String, String> {
    control.gate.add(&entry)
}
#[tauri::command]
pub fn remove_control_origin(control: State<Control>, entry: String) -> Result<(), String> {
    control.gate.remove(&entry)
}
#[tauri::command]
pub fn set_control_ask(control: State<Control>, ask: bool) -> Result<(), String> {
    control.gate.set_ask(ask)
}
#[tauri::command]
pub fn publish_status(app: tauri::AppHandle, control: State<Control>, snapshot: Value) {
    let capturing = crate::escape::captures(snapshot["status"].as_str().unwrap_or(""));
    crate::escape::update(&app, capturing || snapshot["commandActive"].as_bool() == Some(true), capturing);
    *control.snapshot.lock().unwrap() = snapshot;
}
#[tauri::command]
pub fn control_reply(control: State<Control>, id: String, result: Value) {
    if let Some(sender) = control.pending.lock().unwrap().remove(&id) {
        let _ = sender.send(result);
    }
}
fn header<'a>(request: &'a Request, name: &str) -> Option<&'a str> {
    request
        .headers()
        .iter()
        .find(|h| h.field.as_str().as_str().eq_ignore_ascii_case(name))
        .map(|h| h.value.as_str())
}
/// `cors`: the allowed origin to name in Access-Control-Allow-Origin (never `*`).
fn respond(request: Request, code: u16, value: Value, cors: Option<&str>) {
    let mut response = Response::from_string(if code == 204 {
        String::new()
    } else {
        value.to_string()
    })
    .with_status_code(code)
    .with_header(Header::from_bytes("Content-Type", "application/json").unwrap())
    .with_header(Header::from_bytes("Cache-Control", "no-store").unwrap());
    for (name, value) in cors_headers(cors) {
        response.add_header(Header::from_bytes(name, value).unwrap());
    }
    let _ = request.respond(response);
}
fn cors_headers(origin: Option<&str>) -> Vec<(&'static str, String)> {
    let mut headers = vec![("Vary", "Origin, Access-Control-Request-Method, Access-Control-Request-Headers, Access-Control-Request-Private-Network".to_string())];
    if let Some(origin) = origin {
        headers.extend([
            ("Access-Control-Allow-Origin", origin.to_string()),
            ("Access-Control-Allow-Methods", "GET, POST, OPTIONS".into()),
            ("Access-Control-Allow-Headers", "Content-Type, Authorization, X-Operator-Token".into()),
            ("Access-Control-Allow-Private-Network", "true".into()),
        ]);
    }
    headers
}
fn trusted_request(request: &Request, port: u16) -> bool {
    header(request, "Host").is_some_and(|host| {
        host.strip_suffix(&format!(":{port}")).is_some_and(|name| matches!(name, "127.0.0.1" | "localhost"))
    })
}
fn valid_preflight(request: &Request) -> bool {
    let expected_method = if request.url() == "/status" {
        "GET"
    } else {
        "POST"
    };
    header(request, "Origin").is_some()
        && header(request, "Access-Control-Request-Method") == Some(expected_method)
        && header(request, "Access-Control-Request-Headers").is_none_or(|headers| {
            headers
                .split(',')
                .all(|name| ["content-type", "authorization", "x-operator-token"].iter().any(|allowed| name.trim().eq_ignore_ascii_case(allowed)))
        })
}

/// What a request wants, for the approval prompt; None for unknown routes and methods.
fn action(url: &str, method: &str) -> Option<&'static str> {
    Some(match (url, method) {
        ("/status", "GET") => "read the dictation status",
        ("/dictate", "POST") => "start or stop dictation",
        ("/dictate/start", "POST") => "start dictation",
        ("/dictate/stop", "POST") => "stop dictation",
        ("/dictate-stop", "POST") => "stop dictation and paste the text",
        ("/dictate/cancel", "POST") => "cancel dictation",
        _ => return None,
    })
}
fn parse_options(body: &str) -> Result<Options, serde_json::Error> {
    serde_json::from_str(if body.trim().is_empty() { "{}" } else { body })
}
/// 32 random bytes as 64 hex digits.
fn new_token() -> Result<String, String> {
    use std::io::Read;
    let mut bytes = [0u8; 32];
    std::fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .map_err(|e| format!("Could not create the Local API token: {e}"))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}
fn valid_token(token: &str) -> bool {
    token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit())
}
/// `Authorization: Bearer <token>` or `X-Operator-Token: <token>`, compared in constant time.
fn authorized(request: &Request, token: &str) -> bool {
    let bearer = header(request, "Authorization").and_then(|value| {
        let (scheme, rest) = value.trim().split_once(' ')?;
        scheme.eq_ignore_ascii_case("bearer").then(|| rest.trim())
    });
    let given = bearer.or_else(|| header(request, "X-Operator-Token").map(str::trim));
    given.is_some_and(|given| {
        !token.is_empty()
            && given.len() == token.len()
            && given.bytes().zip(token.bytes()).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0
    })
}
/// control.json. Files from older builds lack the token (`enabled` only) or the website
/// fields; those get defaults.
#[derive(Debug, PartialEq)]
struct Saved {
    enabled: Option<bool>,
    /// None: the product's default port.
    port: Option<u16>,
    token: Option<String>,
    allowed: Vec<String>,
    ask: bool,
}
impl Default for Saved {
    fn default() -> Self {
        Saved { enabled: None, port: None, token: None, allowed: vec![], ask: true }
    }
}
/// Writes the current settings (one writer at a time).
fn persist(control: &Control, path: &std::path::Path) -> Result<(), String> {
    let _write = control.write.lock().unwrap();
    let (allowed, ask) = control.gate.settings();
    let token = control.token.lock().unwrap().clone();
    let port = Some(control.port()).filter(|port| *port != PORT);
    save_config(path, &Saved { enabled: Some(control.enabled.load(Ordering::Acquire)), port, token: Some(token), allowed, ask })
}
/// Writes control.json atomically, readable by its owner only (0600): it holds the token.
fn save_config(path: &std::path::Path, saved: &Saved) -> Result<(), String> {
    use std::io::Write;
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    std::fs::create_dir_all(path.parent().unwrap()).map_err(|e| e.to_string())?;
    let temp = path.with_extension("tmp");
    let _ = std::fs::remove_file(&temp);
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&temp).map_err(|e| e.to_string())?;
    let mut value = json!({"enabled":saved.enabled.unwrap_or(false),"token":saved.token,"allowedOrigins":saved.allowed,"askOrigins":saved.ask});
    if let Some(port) = saved.port { value["port"] = json!(port); }
    file.write_all(serde_json::to_string_pretty(&value).unwrap().as_bytes()).map_err(|e| e.to_string())?;
    file.set_permissions(std::fs::Permissions::from_mode(0o600)).map_err(|e| e.to_string())?;
    drop(file);
    std::fs::rename(temp, path).map_err(|e| e.to_string())
}
/// The saved settings. A missing file means a new installation (`enabled: None`); a missing or
/// malformed token (installs from before the token) gets a new one.
fn load_config(path: &std::path::Path) -> Saved {
    let saved = std::fs::read(path).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok());
    let Some(saved) = saved else { return Saved::default() };
    Saved {
        enabled: Some(saved["enabled"].as_bool().unwrap_or(false)),
        port: saved["port"].as_u64().and_then(|p| u16::try_from(p).ok()).filter(|p| valid_port(*p)),
        token: saved["token"].as_str().filter(|t| valid_token(t)).map(str::to_owned),
        allowed: saved["allowedOrigins"].as_array().map(|list| list.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect()).unwrap_or_default(),
        ask: saved["askOrigins"].as_bool().unwrap_or(true),
    }
}
fn config_path(app: &tauri::AppHandle) -> Result<std::path::PathBuf, String> {
    Ok(app
        .path()
        .app_config_dir()
        .map_err(|e| e.to_string())?
        .join("control.json"))
}
pub fn start(app: tauri::AppHandle) {
    let control = app.state::<Control>();
    let path = config_path(&app);
    let saved = path.as_ref().map(|p| load_config(p)).unwrap_or_default();
    // The Local API is off for new installations.
    let enabled = saved.enabled.unwrap_or(false);
    control.enabled.store(enabled, Ordering::Release);
    control.port.store(saved.port.unwrap_or(0), Ordering::Release);
    control.gate.load(&saved.allowed, saved.ask);
    let handle = app.clone();
    control.gate.configure(
        Arc::new(crate::prompt::ask),
        Arc::new(move || persist(&handle.state::<Control>(), &config_path(&handle)?)),
    );
    // Each install gets its own token on first launch, including installs from before tokens.
    let token = match saved.token {
        Some(token) => Ok(token),
        None => new_token().and_then(|token| {
            *control.token.lock().unwrap() = token.clone();
            persist(&control, path.as_ref().map_err(|e| e.clone())?).map(|_| token)
        }),
    };
    match token {
        Ok(token) => *control.token.lock().unwrap() = token,
        Err(error) => {
            control.token.lock().unwrap().clear();
            // Without a token every request is refused; say why in Settings.
            *control.error.lock().unwrap() = Some(error);
            return;
        }
    }
    if enabled {
        if let Err(error) = set_control_enabled(app.clone(), true) {
            *app.state::<Control>().error.lock().unwrap() = Some(error);
        }
    }
}
#[tauri::command]
pub fn set_control_enabled(app: tauri::AppHandle, enabled: bool) -> Result<(), String> {
    let control = app.state::<Control>();
    let mut lifecycle = control.lifecycle.lock().unwrap();
    let socket = if enabled && lifecycle.is_none() {
        Some(bind(control.port())?)
    } else {
        None
    };
    let token = control.token.lock().unwrap().clone();
    if !valid_token(&token) {
        return Err("The Local API has no token; restart Operator.".into());
    }
    let was = control.enabled.swap(enabled, Ordering::AcqRel);
    persist(&control, &config_path(&app)?).inspect_err(|_| control.enabled.store(was, Ordering::Release))?;
    if !enabled {
        // An open website prompt closes; its requests get 403.
        crate::prompt::cancel();
        for (_, sender) in control.pending.lock().unwrap().drain() {
            let _ = sender.send(json!({"code":503,"error":"Local API disabled"}));
        }
        if let Some(listener) = lifecycle.take() {
            listener.socket.stop();
            let _ = listener.thread.join();
            // Dropping the last reference closes the socket.
        }
    } else if let Some(socket) = socket {
        let socket = Arc::new(socket);
        let (shared, handle) = (socket.clone(), app.clone());
        let thread = std::thread::spawn(move || serve(handle, shared));
        *lifecycle = Some(Listener { socket, thread });
    }
    *control.error.lock().unwrap() = None;
    Ok(())
}
fn bind(port: u16) -> Result<Socket, String> {
    Socket::bind(SocketAddr::from(([127, 0, 0, 1], port))).map_err(|e| {
        if e.kind() == std::io::ErrorKind::AddrInUse { format!("Port {port} is in use by another app.") } else { e.to_string() }
    })
}
/// Settings → Local API → Port. A running API moves at once: the new port is bound first, so a
/// port in use changes nothing. 0 restores the product's default.
#[tauri::command]
pub fn set_control_port(app: tauri::AppHandle, port: u16) -> Result<Value, String> {
    let port = if port == 0 { PORT } else { port };
    if !valid_port(port) { return Err("Choose a port from 1024 to 65535.".into()); }
    let control = app.state::<Control>();
    let mut lifecycle = control.lifecycle.lock().unwrap();
    if port != control.port() {
        let socket = if lifecycle.is_some() { Some(bind(port)?) } else { None };
        let was = control.port.swap(if port == PORT { 0 } else { port }, Ordering::AcqRel);
        if let Err(error) = persist(&control, &config_path(&app)?) {
            control.port.store(was, Ordering::Release);
            return Err(error);
        }
        if let Some(socket) = socket {
            // Requests waiting on the old port finish there; new ones use the new port.
            if let Some(listener) = lifecycle.take() {
                listener.socket.stop();
                let _ = listener.thread.join();
            }
            let socket = Arc::new(socket);
            let (shared, handle) = (socket.clone(), app.clone());
            let thread = std::thread::spawn(move || serve(handle, shared));
            *lifecycle = Some(Listener { socket, thread });
        }
    }
    drop(lifecycle);
    Ok(control_status(control))
}
/// The listening socket. tiny_http ends its accept loop for good on the first accept error
/// (macOS returns ECONNABORTED when a client resets a connection before it is accepted) and
/// closes the socket; `next` then listens again, so the Local API never stops on its own.
struct Socket {
    address: SocketAddr,
    stop: AtomicBool,
    server: Mutex<Arc<Server>>,
}
impl Socket {
    fn bind(address: SocketAddr) -> std::io::Result<Socket> {
        let server = Server::http(address).map_err(std::io::Error::other)?;
        Ok(Socket { address, stop: AtomicBool::new(false), server: Mutex::new(Arc::new(server)) })
    }
    fn current(&self) -> Arc<Server> {
        self.server.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }
    fn stopped(&self) -> bool {
        self.stop.load(Ordering::Acquire)
    }
    /// Ends `next` (turning the API off). The flag is set before the current server is read,
    /// so a server `relisten` stores later is never waited on: `next` checks the flag first.
    fn stop(&self) {
        self.stop.store(true, Ordering::Release);
        self.current().unblock();
    }
    /// Blocks until a request arrives; None once stopped.
    fn next(&self) -> Option<Request> {
        let mut server = self.current();
        loop {
            if self.stopped() {
                return None;
            }
            match server.recv() {
                Ok(request) => return Some(request),
                Err(_) if self.stopped() => return None,
                Err(error) => {
                    eprintln!("Local API: the listener stopped ({error}); listening again.");
                    server = self.relisten()?;
                }
            }
        }
    }
    /// A new server on the same address, retried until it binds or the API is turned off.
    fn relisten(&self) -> Option<Arc<Server>> {
        loop {
            std::thread::sleep(Duration::from_millis(200));
            if self.stopped() {
                return None;
            }
            if let Ok(server) = Server::http(self.address) {
                let server = Arc::new(server);
                *self.server.lock().unwrap_or_else(PoisonError::into_inner) = server.clone();
                return Some(server);
            }
        }
    }
}
fn serve(app: tauri::AppHandle, socket: Arc<Socket>) {
    // Blocks until a request arrives; set_control_enabled(false) unblocks it.
    while let Some(request) = socket.next() {
        if socket.stopped() {
            respond(request, 503, json!({"error":"Local API disabled"}), None);
            break;
        }
        let control = app.state::<Control>();
        if control.requests.fetch_add(1, Ordering::AcqRel) >= 32 {
            control.requests.fetch_sub(1, Ordering::AcqRel);
            respond(request, 503, json!({"error":"Too many pending requests"}), None);
            continue;
        }
        let handle = app.clone();
        std::thread::spawn(move || {
            handle_request(handle.clone(), request);
            handle
                .state::<Control>()
                .requests
                .fetch_sub(1, Ordering::AcqRel);
        });
    }
}
/// Host check, CORS preflight and access, before routing. Answers refused requests and
/// preflights itself; otherwise returns the request and the origin to name in CORS headers.
///
/// A request with an `Origin` header comes from a web page: it gets in when its origin is
/// allowed (or approved in the prompt, while the request waits) or when it carries the token.
/// A request without one (scripts, curl) needs the token.
fn admit(control: &Control, request: Request) -> Option<(Request, Option<String>)> {
    if !trusted_request(&request, control.port()) {
        respond(request, 403, json!({"error":format!("Use localhost or 127.0.0.1 to reach {}.", crate::LOCAL_API_PRODUCT)}), None);
        return None;
    }
    let origin = header(&request, "Origin").map(str::to_owned);
    // Name the origin in CORS headers whenever it is a website, so a refused page can read why.
    let reflect = origin.as_deref().and_then(Origin::parse).map(|o| o.to_string());
    let refuse = |request: Request, refusal: crate::origins::Refusal| {
        let body = refusal.body(origin.as_deref().unwrap_or(""), crate::LOCAL_API_PRODUCT, control.gate.timeout());
        respond(request, 403, body, reflect.as_deref());
    };
    if request.method() == &Method::Options {
        let wanted = header(&request, "Access-Control-Request-Method").and_then(|m| action(request.url(), m));
        if action(request.url(), if request.url() == "/status" { "GET" } else { "POST" }).is_none() {
            respond(request, 404, json!({"error":"Unknown route"}), None);
        } else if let (true, Some(origin), Some(wanted)) = (valid_preflight(&request), origin.as_deref(), wanted) {
            match control.gate.admit(origin, wanted) {
                Ok(allowed) => respond(request, 204, json!(null), Some(&allowed)),
                Err(refusal) => refuse(request, refusal),
            }
        } else {
            respond(request, 403, json!({"error":"Preflight method or headers not allowed"}), None);
        }
        return None;
    }
    let token = control.token.lock().unwrap().clone();
    let with_token = authorized(&request, &token);
    let wanted = action(request.url(), request.method().as_str());
    match origin.as_deref() {
        None if with_token => Some((request, None)),
        None => {
            respond(request, 401, json!({"error":"Send the Local API token as Authorization: Bearer <token> or X-Operator-Token. Settings → Local API shows it."}), None);
            None
        }
        Some(origin) if with_token => {
            control.gate.note_token(origin, wanted.unwrap_or("use the Local API"));
            Some((request, reflect.clone()))
        }
        // Unknown routes and methods never prompt: only an allowed website learns more.
        Some(origin) => match wanted.map_or_else(|| control.gate.check(origin), |wanted| control.gate.admit(origin, wanted)) {
            Ok(allowed) => Some((request, Some(allowed))),
            Err(refusal) => {
                refuse(request, refusal);
                None
            }
        },
    }
}
fn handle_request(app: tauri::AppHandle, request: Request) {
    let control = app.state::<Control>();
    let Some((mut request, cors)) = admit(&control, request) else { return };
    let cors = cors.as_deref();
    if request.url() == "/status" && request.method() == &Method::Get {
        let mut snapshot = control.snapshot.lock().unwrap().clone();
        if !snapshot.is_object() {
            snapshot = json!({"status":"starting"});
        }
        snapshot["keyboard"] = crate::keyboard::status();
        respond(request, 200, snapshot, cors);
        return;
    }
    let action = match request.url() {
        "/dictate" => "toggle",
        "/dictate/start" => "start",
        "/dictate/stop" => "stop",
        "/dictate-stop" => "stopAndWait",
        "/dictate/cancel" => "cancel",
        _ => {
            respond(request, 404, json!({"error":"Unknown route"}), cors);
            return;
        }
    };
    if request.method() != &Method::Post {
        respond(
            request,
            405,
            json!({"error":"Use POST for recording controls"}),
            cors,
        );
        return;
    }
    // Require a bounded body; no streaming/chunked request bodies.
    if request.body_length().is_some_and(|n| n > 1024)
        || request.headers().iter().any(|h| {
            h.field.equiv("Transfer-Encoding")
                || h.field.equiv("Upgrade")
                || (h.field.equiv("Connection")
                    && h.value.as_str().to_ascii_lowercase().contains("upgrade"))
        })
    {
        respond(
            request,
            413,
            json!({"error":"Body must be at most 1024 bytes; streaming bodies and upgrades are unsupported"}),
            cors,
        );
        return;
    }
    let mut body = String::new();
    if request.as_reader().read_to_string(&mut body).is_err() {
        respond(request, 400, json!({"error":"Invalid body"}), cors);
        return;
    }
    let options = match parse_options(&body) {
        Ok(options) => options,
        Err(_) => {
            respond(
                request,
                400,
                json!({"error":"Expected an empty body or JSON object with optional boolean paste"}),
                cors,
            );
            return;
        }
    };
    let id = control.sequence.fetch_add(1, Ordering::Relaxed).to_string();
    let (tx, rx) = mpsc::channel();
    control.pending.lock().unwrap().insert(id.clone(), tx);
    let expires = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis()
        + 3000;
    let sent = app.emit(
        "dictation-control",
        json!({"id":id,"action":action,"paste":options.paste,"expires":expires}),
    );
    let result = if sent.is_ok() {
        rx.recv_timeout(Duration::from_secs(if action == "stopAndWait" {
            120
        } else {
            3
        }))
        .ok()
    } else {
        None
    };
    control.pending.lock().unwrap().remove(&id);
    match result {
        Some(result) => {
            let code = result["code"].as_u64().unwrap_or(500) as u16;
            respond(request, code, result, cors);
        }
        None => respond(
            request,
            if action == "stopAndWait" { 504 } else { 503 },
            json!({"error":format!("{} did not finish the request in time. Check /status before retrying.", crate::LOCAL_API_PRODUCT)}),
            cors,
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cancel_is_a_route() {
        // Annotator cancels its comment panel's dictation with it.
        assert_eq!(action("/dictate/cancel", "POST"), Some("cancel dictation"));
        assert_eq!(action("/dictate/cancel", "GET"), None);
    }
    fn browser_request(origin: &str) -> Request {
        tiny_http::TestRequest::new()
            .with_path("/dictate")
            .with_header(Header::from_bytes("Host", format!("127.0.0.1:{PORT}")).unwrap())
            .with_header(Header::from_bytes("Origin", origin).unwrap())
            .with_header(Header::from_bytes("Sec-Fetch-Site", "cross-site").unwrap())
            .with_header(Header::from_bytes("Access-Control-Request-Method", "POST").unwrap())
            .with_header(
                Header::from_bytes("Access-Control-Request-Headers", "content-type").unwrap(),
            )
            .into()
    }
    #[test]
    fn preflights_need_their_shape_and_a_local_host() {
        for origin in [
            "null",
            "https://example.com",
            "https://annotate.example.test",
            "http://localhost:3000",
        ] {
            let request = browser_request(origin);
            assert!(trusted_request(&request, PORT));
            assert!(valid_preflight(&request));
        }
        for host in [format!("example.com:{PORT}"), "127.0.0.1:1".into(), format!("127.0.0.1:{PORT}.evil"), format!("evil127.0.0.1:{PORT}")] {
            let foreign: Request = tiny_http::TestRequest::new()
                .with_header(Header::from_bytes("Host", host).unwrap())
                .into();
            assert!(!trusted_request(&foreign, PORT));
        }
    }
    fn request(headers: &[(&str, &str)]) -> Request {
        let mut r = tiny_http::TestRequest::new().with_path("/status").with_header(Header::from_bytes("Host", format!("127.0.0.1:{PORT}")).unwrap());
        for (name, value) in headers {
            r = r.with_header(Header::from_bytes(*name, *value).unwrap());
        }
        r.into()
    }
    #[test]
    fn requests_need_the_token() {
        let token = new_token().unwrap();
        assert!(valid_token(&token));
        assert_ne!(token, new_token().unwrap());
        let bearer = format!("Bearer {token}");
        let lower = format!("bearer {token}");
        assert!(authorized(&request(&[("Authorization", &bearer)]), &token));
        assert!(authorized(&request(&[("Authorization", &lower)]), &token));
        assert!(authorized(&request(&[("X-Operator-Token", &token)]), &token));
        let wrong = format!("Bearer {}", new_token().unwrap());
        let short = format!("Bearer {}", &token[..63]);
        let basic = format!("Basic {token}");
        for headers in [vec![], vec![("Authorization", wrong.as_str())], vec![("Authorization", short.as_str())], vec![("Authorization", basic.as_str())], vec![("Authorization", token.as_str())], vec![("X-Operator-Token", "")]] {
            assert!(!authorized(&request(&headers), &token), "{headers:?}");
        }
        // No token (it could not be created): nothing gets in, not even an empty header.
        assert!(!authorized(&request(&[("X-Operator-Token", "")]), ""));
        assert!(!authorized(&request(&[("Authorization", "Bearer ")]), ""));
    }
    #[test]
    fn preflight_allows_the_token_headers() {
        let preflight: Request = tiny_http::TestRequest::new()
            .with_path("/dictate")
            .with_header(Header::from_bytes("Host", format!("127.0.0.1:{PORT}")).unwrap())
            .with_header(Header::from_bytes("Origin", "https://example.com").unwrap())
            .with_header(Header::from_bytes("Access-Control-Request-Method", "POST").unwrap())
            .with_header(Header::from_bytes("Access-Control-Request-Headers", "content-type, authorization, x-operator-token").unwrap())
            .into();
        assert!(valid_preflight(&preflight));
        let other: Request = tiny_http::TestRequest::new()
            .with_path("/dictate")
            .with_header(Header::from_bytes("Origin", "https://example.com").unwrap())
            .with_header(Header::from_bytes("Access-Control-Request-Method", "POST").unwrap())
            .with_header(Header::from_bytes("Access-Control-Request-Headers", "x-other").unwrap())
            .into();
        assert!(!valid_preflight(&other));
    }
    #[test]
    fn config_keeps_the_token_private_and_old_files_working() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("operator-control-{}", std::process::id()));
        let path = dir.join("control.json");
        assert_eq!(load_config(&path), Saved::default());
        assert!(Saved::default().ask);
        // An install from before tokens: enabled, no token.
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(&path, r#"{"enabled":true}"#).unwrap();
        assert_eq!(load_config(&path), Saved { enabled: Some(true), ..Saved::default() });
        // An install from before the website list.
        let token = new_token().unwrap();
        std::fs::write(&path, format!(r#"{{"enabled":true,"token":"{token}"}}"#)).unwrap();
        assert_eq!(load_config(&path), Saved { enabled: Some(true), port: None, token: Some(token.clone()), allowed: vec![], ask: true });
        let saved = Saved { enabled: Some(true), port: None, token: Some(token.clone()), allowed: vec!["http://tool.test:8000".into(), "*.abc.test".into()], ask: false };
        save_config(&path, &saved).unwrap();
        assert_eq!(load_config(&path), saved);
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(!dir.join("control.tmp").exists());
        save_config(&path, &Saved { enabled: Some(false), ..saved }).unwrap();
        assert_eq!(load_config(&path).enabled, Some(false));
        // A chosen port survives; ports below 1024 and nonsense mean the default.
        save_config(&path, &Saved { enabled: Some(false), port: Some(15000), token: Some(token.clone()), allowed: vec![], ask: true }).unwrap();
        assert_eq!(load_config(&path).port, Some(15000));
        for bad in [r#""port":80"#, r#""port":70000"#, r#""port":"x""#] {
            std::fs::write(&path, format!(r#"{{"enabled":true,{bad}}}"#)).unwrap();
            assert_eq!(load_config(&path).port, None, "{bad}");
        }
        std::fs::write(&path, r#"{"enabled":true,"token":"short"}"#).unwrap();
        assert_eq!(load_config(&path).token, None);
        std::fs::remove_dir_all(&dir).unwrap();
    }
    #[test]
    fn persist_writes_the_current_settings() {
        let dir = std::env::temp_dir().join(format!("operator-persist-{}", std::process::id()));
        let path = dir.join("control.json");
        let control = Control::default();
        *control.token.lock().unwrap() = new_token().unwrap();
        control.enabled.store(true, Ordering::Release);
        control.gate.add("*.test").unwrap();
        control.gate.set_ask(false).unwrap();
        persist(&control, &path).unwrap();
        let saved = load_config(&path);
        assert_eq!((saved.enabled, saved.allowed, saved.ask), (Some(true), vec!["*.test".to_string()], false));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// A real server running `admit`, answering admitted requests with 200 (204 for preflights,
    /// from `admit` itself). The prompt answers `answer` after 100 ms.
    fn server(answer: crate::origins::Answer, timeout: Duration) -> (u16, Arc<Control>, Arc<Mutex<u32>>) {
        let control = Arc::new(Control::default());
        *control.token.lock().unwrap() = "a".repeat(64);
        let prompts = Arc::new(Mutex::new(0));
        let counted = prompts.clone();
        control.gate.configure(
            Arc::new(move |_: &crate::origins::Ask, limit| {
                *counted.lock().unwrap() += 1;
                std::thread::sleep(Duration::from_millis(100));
                if limit < Duration::from_millis(100) { crate::origins::Answer::None } else { answer.clone() }
            }),
            Arc::new(|| Ok(())),
        );
        control.gate.set_timeout(timeout);
        let server = Server::http("127.0.0.1:0").unwrap();
        let port = server.server_addr().to_ip().unwrap().port();
        let shared = control.clone();
        std::thread::spawn(move || {
            for request in server.incoming_requests() {
                let control = shared.clone();
                std::thread::spawn(move || {
                    if let Some((request, cors)) = admit(&control, request) {
                        respond(request, 200, json!({"ok":true}), cors.as_deref());
                    }
                });
            }
        });
        (port, control, prompts)
    }
    /// Sends a raw request (the Host header names the product's port, as the browser would).
    fn send(port: u16, method: &str, path: &str, headers: &[(&str, &str)]) -> (u16, Vec<(String, String)>, String) {
        use std::io::{Read as _, Write as _};
        let mut stream = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
        let mut text = format!("{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{PORT}\r\nConnection: close\r\nContent-Length: 0\r\n");
        for (name, value) in headers {
            text += &format!("{name}: {value}\r\n");
        }
        stream.write_all(format!("{text}\r\n").as_bytes()).unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        let (head, body) = response.split_once("\r\n\r\n").unwrap();
        let mut lines = head.lines();
        let code = lines.next().unwrap().split(' ').nth(1).unwrap().parse().unwrap();
        let headers = lines.filter_map(|l| l.split_once(": ")).map(|(n, v)| (n.to_ascii_lowercase(), v.to_string())).collect();
        (code, headers, body.to_string())
    }
    fn get<'a>(headers: &'a [(String, String)], name: &str) -> Option<&'a str> {
        headers.iter().find(|(n, _)| n == name).map(|(_, v)| v.as_str())
    }
    const PREFLIGHT: &[(&str, &str)] = &[("Origin", "http://tool.test:8000"), ("Access-Control-Request-Method", "POST"), ("Access-Control-Request-Headers", "content-type"), ("Access-Control-Request-Private-Network", "true")];
    #[test]
    fn an_approved_preflight_reflects_the_origin_and_the_request_follows_without_a_prompt() {
        let (port, control, prompts) = server(crate::origins::Answer::Allow, Duration::from_secs(5));
        let (code, headers, _) = send(port, "OPTIONS", "/dictate", PREFLIGHT);
        assert_eq!(code, 204);
        assert_eq!(get(&headers, "access-control-allow-origin"), Some("http://tool.test:8000"));
        assert_eq!(get(&headers, "access-control-allow-private-network"), Some("true"));
        assert_eq!(get(&headers, "access-control-allow-methods"), Some("GET, POST, OPTIONS"));
        assert!(get(&headers, "access-control-allow-headers").unwrap().contains("X-Operator-Token"));
        assert!(get(&headers, "vary").unwrap().starts_with("Origin"));
        let (code, headers, _) = send(port, "POST", "/dictate", &[("Origin", "http://tool.test:8000")]);
        assert_eq!((code, get(&headers, "access-control-allow-origin")), (200, Some("http://tool.test:8000")));
        assert_eq!(*prompts.lock().unwrap(), 1);
        assert_eq!(control.gate.settings().0, vec!["http://tool.test:8000"]);
        // Another port of the same host is another origin: it asks again.
        send(port, "GET", "/status", &[("Origin", "http://tool.test:8001")]);
        assert_eq!(*prompts.lock().unwrap(), 2);
    }
    #[test]
    fn a_pattern_lets_every_matching_origin_in_without_a_prompt() {
        let (port, control, prompts) = server(crate::origins::Answer::Deny, Duration::from_secs(5));
        control.gate.add("*.test").unwrap();
        for origin in ["http://tool.test:8000", "https://a.b.other.test", "http://x.test"] {
            let (code, headers, _) = send(port, "GET", "/status", &[("Origin", origin)]);
            assert_eq!((code, get(&headers, "access-control-allow-origin")), (200, Some(origin)));
        }
        assert_eq!(*prompts.lock().unwrap(), 0);
    }
    #[test]
    fn a_denied_website_gets_a_readable_403_and_no_second_prompt() {
        let (port, _, prompts) = server(crate::origins::Answer::Deny, Duration::from_secs(5));
        let (code, headers, body) = send(port, "OPTIONS", "/dictate", PREFLIGHT);
        assert_eq!(code, 403);
        assert_eq!(get(&headers, "access-control-allow-origin"), Some("http://tool.test:8000"));
        let body: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(body["error"], "origin_denied");
        assert_eq!(body["origin"], "http://tool.test:8000");
        assert!(body["message"].as_str().unwrap().contains("Settings → Local API"));
        let (code, _, body) = send(port, "POST", "/dictate", &[("Origin", "http://tool.test:8000")]);
        assert_eq!((code, serde_json::from_str::<Value>(&body).unwrap()["error"].as_str()), (403, Some("origin_denied")));
        assert_eq!(*prompts.lock().unwrap(), 1);
    }
    #[test]
    fn concurrent_requests_join_one_prompt() {
        let (port, _, prompts) = server(crate::origins::Answer::Allow, Duration::from_secs(5));
        let threads: Vec<_> = (0..4).map(|_| std::thread::spawn(move || send(port, "POST", "/dictate/start", &[("Origin", "http://tool.test:8000")]).0)).collect();
        for thread in threads {
            assert_eq!(thread.join().unwrap(), 200);
        }
        assert_eq!(*prompts.lock().unwrap(), 1);
    }
    #[test]
    fn an_unanswered_prompt_times_out_with_403() {
        let (port, control, _) = server(crate::origins::Answer::Allow, Duration::from_millis(50));
        let started = std::time::Instant::now();
        let (code, headers, body) = send(port, "POST", "/dictate", &[("Origin", "http://tool.test:8000")]);
        assert!(started.elapsed() >= Duration::from_millis(50));
        assert_eq!((code, get(&headers, "access-control-allow-origin")), (403, Some("http://tool.test:8000")));
        assert_eq!(serde_json::from_str::<Value>(&body).unwrap()["error"], "approval_timed_out");
        assert!(control.gate.settings().0.is_empty());
    }
    #[test]
    fn null_origins_and_unknown_routes_never_prompt() {
        let (port, _, prompts) = server(crate::origins::Answer::Allow, Duration::from_secs(5));
        let (code, headers, body) = send(port, "POST", "/dictate", &[("Origin", "null")]);
        assert_eq!((code, get(&headers, "access-control-allow-origin")), (403, None));
        assert_eq!(serde_json::from_str::<Value>(&body).unwrap()["error"], "origin_not_allowed");
        assert_eq!(send(port, "POST", "/missing", &[("Origin", "http://tool.test")]).0, 403);
        assert_eq!(send(port, "GET", "/dictate", &[("Origin", "http://tool.test")]).0, 403);
        assert_eq!(send(port, "OPTIONS", "/missing", PREFLIGHT).0, 404);
        assert_eq!(send(port, "OPTIONS", "/dictate", &[("Origin", "http://tool.test"), ("Access-Control-Request-Method", "DELETE")]).0, 403);
        assert_eq!(*prompts.lock().unwrap(), 0);
    }
    #[test]
    fn scripts_need_the_token_and_a_token_admits_any_origin() {
        let (port, control, prompts) = server(crate::origins::Answer::Deny, Duration::from_secs(5));
        let token = control.token.lock().unwrap().clone();
        let bearer = format!("Bearer {token}");
        let (code, headers, _) = send(port, "GET", "/status", &[]);
        assert_eq!((code, get(&headers, "access-control-allow-origin")), (401, None));
        let (code, headers, _) = send(port, "GET", "/status", &[("Authorization", &bearer)]);
        assert_eq!((code, get(&headers, "access-control-allow-origin")), (200, None));
        let (code, headers, _) = send(port, "POST", "/dictate", &[("Origin", "https://example.com"), ("X-Operator-Token", &token)]);
        assert_eq!((code, get(&headers, "access-control-allow-origin")), (200, Some("https://example.com")));
        assert_eq!(*prompts.lock().unwrap(), 0);
        assert_eq!(control.gate.overview()["activity"][0]["outcome"], "token");
    }
    #[test]
    fn turning_the_api_off_ends_the_blocking_receive() {
        // serve() blocks in next(); set_control_enabled(false) relies on stop() ending it.
        let socket = Arc::new(Socket::bind(SocketAddr::from(([127, 0, 0, 1], 0))).unwrap());
        let shared = socket.clone();
        let (done, finished) = mpsc::channel();
        std::thread::spawn(move || done.send(shared.next().is_none()).unwrap());
        std::thread::sleep(Duration::from_millis(50));
        socket.stop();
        assert_eq!(finished.recv_timeout(Duration::from_secs(2)), Ok(true));
    }
    #[test]
    fn a_listener_that_stops_on_its_own_listens_again() {
        // tiny_http's receive fails for good once its accept loop ends (an accept error);
        // unblocking without stop() looks the same to next().
        let socket = Arc::new(Socket::bind(SocketAddr::from(([127, 0, 0, 1], 0))).unwrap());
        let first = socket.current();
        let shared = socket.clone();
        let (done, received) = mpsc::channel();
        std::thread::spawn(move || {
            while let Some(request) = shared.next() {
                done.send(request.url().to_string()).unwrap();
                respond(request, 200, json!({}), None);
            }
        });
        std::thread::sleep(Duration::from_millis(50));
        first.unblock();
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while Arc::ptr_eq(&socket.current(), &first) && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        // Port 0 here: the new server has its own port. The app listens on PORT again.
        let port = socket.current().server_addr().to_ip().unwrap().port();
        assert_eq!(send(port, "GET", "/again", &[]).0, 200);
        assert_eq!(received.recv_timeout(Duration::from_secs(2)).as_deref(), Ok("/again"));
        socket.stop();
    }
    #[test]
    fn recording_options_are_strict() {
        assert_eq!(parse_options("").unwrap().paste, None);
        assert_eq!(
            parse_options(r#"{"paste":false}"#).unwrap().paste,
            Some(false)
        );
        assert!(parse_options(r#"{"paste":"false"}"#).is_err());
        assert!(parse_options(r#"{"unexpected":true}"#).is_err());
        assert!(parse_options("null").is_err());
    }
}
