//! Signing this Mac in to an Operator platform (server/docs/platform.md "Device").
//!
//! The device-code flow: `server_sign_in_start` asks the platform for a code and opens its approval
//! page in the browser; `server_sign_in_poll` asks until the user approved or denied. The token goes
//! to the login Keychain, never to the web view's storage; `server_token` reads it at start-up.
//! The device key is a salted SHA-256 of the Mac's hardware UUID, so signing in again on this Mac
//! brings its device record (and usage) back; the UUID itself never leaves the Mac.
use reqwest::Url;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::time::Duration;

const KEYCHAIN_SERVICE: &str = "com.nckrtl.operator.server";
const KEYCHAIN_ACCOUNT: &str = "device-token";
const KEY_SALT: &str = "operator-device-v1:";

fn client() -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(4))
        .timeout(Duration::from_secs(10))
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(|_| "Network unavailable".to_string())
}

/// The platform's base URL, checked: http(s), no path tricks.
fn platform_url(platform: &str) -> Result<Url, String> {
    let text = platform.trim().trim_end_matches('/');
    // A bare name ("operator.example.com") means https; a bare "host:port" http.
    let full = if text.contains("://") { text.to_string() } else if text.contains(':') { format!("http://{text}") } else { format!("https://{text}") };
    let url = Url::parse(&full).map_err(|_| "Enter the platform's address, e.g. https://operator.example.com".to_string())?;
    if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none() {
        return Err("The platform's address must start with http:// or https://".into());
    }
    Ok(url)
}

fn endpoint(base: &Url, path: &str) -> Result<Url, String> {
    base.join(path).map_err(|_| "Invalid platform address".to_string())
}

fn command_output(program: &str, args: &[&str]) -> Option<String> {
    let output = std::process::Command::new(program).args(args).output().ok()?;
    output.status.success().then(|| String::from_utf8_lossy(&output.stdout).into_owned())
}

/// A product-specific salted hash of the hardware UUID, stable across sign-ins.
fn device_key() -> Result<String, String> {
    let text = command_output("/usr/sbin/ioreg", &["-rd1", "-c", "IOPlatformExpertDevice"]).ok_or("Cannot read this Mac's identity")?;
    let uuid = text
        .lines()
        .find(|line| line.contains("\"IOPlatformUUID\""))
        .and_then(|line| line.split('"').nth(3))
        .ok_or("Cannot read this Mac's identity")?;
    Ok(format!("{:x}", Sha256::digest(format!("{KEY_SALT}{uuid}").as_bytes())))
}

fn device_name() -> String {
    command_output("/usr/sbin/scutil", &["--get", "ComputerName"])
        .map(|name| name.trim().to_string())
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| "Mac".into())
}

fn store_token(token: &str) -> Result<(), String> {
    security_framework::passwords::set_generic_password(KEYCHAIN_SERVICE, KEYCHAIN_ACCOUNT, token.as_bytes())
        .map_err(|error| format!("Could not save the sign-in to the Keychain: {error}"))
}

fn read_token() -> Option<String> {
    let bytes = security_framework::passwords::get_generic_password(KEYCHAIN_SERVICE, KEYCHAIN_ACCOUNT).ok()?;
    String::from_utf8(bytes).ok().filter(|token| !token.is_empty())
}

/// Starts a sign-in: the platform's code, its approval page opened in the browser.
#[tauri::command]
pub async fn server_sign_in_start(window: tauri::Window, platform: String) -> Result<Value, String> {
    if window.label() != "main" { return Err("Available only in Operator".into()); }
    let base = platform_url(&platform)?;
    let key = tauri::async_runtime::spawn_blocking(device_key).await.map_err(|_| "Cannot read this Mac's identity")??;
    let name = tauri::async_runtime::spawn_blocking(device_name).await.unwrap_or_else(|_| "Mac".into());
    let response = client()?
        .post(endpoint(&base, "/api/devices/authorize")?)
        .header("Accept", "application/json")
        .json(&json!({ "name": name, "platform": "mac", "device_key": key }))
        .send()
        .await
        .map_err(|_| format!("The platform does not answer at {base}"))?;
    if !response.status().is_success() {
        return Err(format!("The platform refused the sign-in ({})", response.status().as_u16()));
    }
    let body: Value = response.json().await.map_err(|_| "Unexpected answer from the platform")?;
    // Only open pages on the platform the user entered.
    let page = body["verification_uri_complete"].as_str().and_then(|url| Url::parse(url).ok())
        .filter(|url| url.origin() == base.origin())
        .ok_or("Unexpected answer from the platform")?;
    std::process::Command::new("/usr/bin/open").arg(page.as_str()).spawn().map_err(|_| "Could not open the browser")?;
    Ok(json!({
        "deviceCode": body["device_code"], "userCode": body["user_code"], "page": page.as_str(),
        "interval": body["interval"], "expiresIn": body["expires_in"], "name": name,
    }))
}

/// One poll: pending, denied or expired; once approved the token goes to the Keychain and comes back.
#[tauri::command]
pub async fn server_sign_in_poll(window: tauri::Window, platform: String, device_code: String) -> Result<Value, String> {
    if window.label() != "main" { return Err("Available only in Operator".into()); }
    let base = platform_url(&platform)?;
    let response = client()?
        .post(endpoint(&base, "/api/devices/token")?)
        .header("Accept", "application/json")
        .json(&json!({ "device_code": device_code }))
        .send()
        .await
        .map_err(|_| format!("The platform does not answer at {base}"))?;
    let body: Value = response.json().await.map_err(|_| "Unexpected answer from the platform")?;
    let Some(token) = body["token"].as_str() else {
        let status = match body["error"].as_str() {
            Some("authorization_pending") | Some("slow_down") => "pending",
            Some("access_denied") => "denied",
            _ => "expired",
        };
        return Ok(json!({ "status": status }));
    };
    let stored = token.to_string();
    tauri::async_runtime::spawn_blocking(move || store_token(&stored)).await.map_err(|_| "Keychain unavailable")??;
    Ok(json!({
        "status": "approved", "token": token, "user": body["user"], "team": body["team"],
        "device": body["device"]["name"], "addresses": body["addresses"],
    }))
}

/// The stored device token, if this Mac is signed in.
#[tauri::command]
pub async fn server_token() -> Option<String> {
    tauri::async_runtime::spawn_blocking(read_token).await.ok().flatten()
}

/// Signs out: the platform drops the device (best effort), the Keychain forgets the token.
#[tauri::command]
pub async fn server_sign_out(window: tauri::Window, platform: String) -> Result<(), String> {
    if window.label() != "main" { return Err("Available only in Operator".into()); }
    if let (Ok(base), Some(token)) = (platform_url(&platform), tauri::async_runtime::spawn_blocking(read_token).await.ok().flatten()) {
        if let (Ok(client), Ok(url)) = (client(), endpoint(&base, "/api/devices/sign-out")) {
            let _ = client.post(url).header("Accept", "application/json").bearer_auth(token).send().await;
        }
    }
    tauri::async_runtime::spawn_blocking(|| {
        let _ = security_framework::passwords::delete_generic_password(KEYCHAIN_SERVICE, KEYCHAIN_ACCOUNT);
    })
    .await
    .map_err(|_| "Keychain unavailable".to_string())
}

/// The OpenAI port on the engine's host. Dictionary sync uses it (`/v1/dictionary`).
/// The worker address is port 12330; the same host on 12331 is the dictionary.
fn openai_base(addresses: &str) -> Result<Url, String> {
    let first = addresses.split(',').map(str::trim).find(|item| !item.is_empty()).ok_or("Sign in to use the server.")?;
    let (secure, rest) = if let Some(rest) = first.strip_prefix("wss://") {
        (true, rest)
    } else if let Some(rest) = first.strip_prefix("https://") {
        (true, rest)
    } else if let Some(rest) = first.strip_prefix("ws://") {
        (false, rest)
    } else {
        (false, first.strip_prefix("http://").unwrap_or(first))
    };
    let hostport = rest.split('/').next().unwrap_or("");
    let Some((host, port)) = hostport.rsplit_once(':') else {
        return Err("The server address needs a host and a port.".into());
    };
    let Ok(port) = port.parse::<u16>() else {
        return Err("The server address needs a host and a port.".into());
    };
    if host.is_empty() || host.contains(' ') {
        return Err("The server address needs a host and a port.".into());
    }
    let port = if port == 12330 { 12331 } else { port };
    let scheme = if secure { "https" } else { "http" };
    Url::parse(&format!("{scheme}://{host}:{port}/")).map_err(|_| "The server address is not valid.".into())
}

fn is_uuid(id: &str) -> bool {
    let parts: Vec<&str> = id.split('-').collect();
    parts.len() == 5
        && [8, 4, 4, 4, 12] == [parts[0].len(), parts[1].len(), parts[2].len(), parts[3].len(), parts[4].len()]
        && parts.iter().all(|part| part.chars().all(|c| c.is_ascii_hexdigit()))
}

fn dictionary_path(method: &str, id: &Option<String>) -> Result<String, String> {
    match method {
        "GET" => Ok("/v1/dictionary".into()),
        "PUT" | "DELETE" => {
            let id = id.as_deref().unwrap_or("").trim().to_ascii_lowercase();
            if !is_uuid(&id) {
                return Err("The word id must be a UUID.".into());
            }
            Ok(format!("/v1/dictionary/{id}"))
        }
        _ => Err("Unexpected dictionary request.".into()),
    }
}

/// One dictionary call for the signed-in Mac. `method` is GET, PUT or DELETE.
/// PUT sends `{word, apps: []}`: only a generic word is shared with the phone.
#[tauri::command]
pub async fn server_dictionary(
    window: tauri::Window,
    addresses: String,
    token: String,
    method: String,
    id: Option<String>,
    word: Option<String>,
    since: Option<f64>,
) -> Result<Value, String> {
    if window.label() != "main" {
        return Err("Available only in Operator".into());
    }
    let method = method.to_ascii_uppercase();
    let path = dictionary_path(&method, &id)?;
    let mut url = openai_base(&addresses)?.join(&path[1..]).map_err(|_| "The server address is not valid.".to_string())?;
    if method == "GET" {
        if let Some(since) = since {
            url.set_query(Some(&format!("since={since}")));
        }
    }
    let client = client()?;
    let request = match method.as_str() {
        "GET" => client.get(url),
        "DELETE" => client.delete(url),
        "PUT" => client.put(url).json(&json!({ "word": word.unwrap_or_default(), "apps": [] })),
        _ => return Err("Unexpected dictionary request.".into()),
    };
    let response = request
        .header("Accept", "application/json")
        .bearer_auth(token.trim())
        .send()
        .await
        .map_err(|_| "Cannot reach the Operator server.".to_string())?;
    let status = response.status().as_u16();
    let body: Value = response.json().await.unwrap_or(Value::Null);
    Ok(json!({ "status": status, "body": body }))
}

/// Send the final dictated text and its destination, not intermediate model results.
#[tauri::command]
pub async fn server_transcript(window: tauri::Window, platform: String, transcript: Value) -> Result<(), String> {
    if window.label() != "main" { return Err("Available only in Operator".into()); }
    let base = platform_url(&platform)?;
    let token = tauri::async_runtime::spawn_blocking(read_token).await.ok().flatten().ok_or("Sign in to use the server.")?;
    let response = client()?.post(endpoint(&base, "/api/devices/transcripts")?)
        .header("Accept", "application/json").bearer_auth(token).json(&transcript)
        .send().await.map_err(|_| "Cannot reach the Operator server.".to_string())?;
    if !response.status().is_success() {
        return Err(format!("Could not save the transcript ({})", response.status().as_u16()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn platform_addresses() {
        assert_eq!(platform_url("192.0.2.7:12332").unwrap().as_str(), "http://192.0.2.7:12332/");
        assert_eq!(platform_url("https://operator.example/").unwrap().as_str(), "https://operator.example/");
        assert!(platform_url("ftp://operator.example").is_err());
        assert!(platform_url("").is_err());
        let base = platform_url("http://192.0.2.7:12332").unwrap();
        assert_eq!(endpoint(&base, "/api/devices/token").unwrap().as_str(), "http://192.0.2.7:12332/api/devices/token");
        assert_eq!(openai_base("192.0.2.7:12330, 198.51.100.20:12330").unwrap().as_str(), "http://192.0.2.7:12331/");
        assert_eq!(openai_base("wss://operator.example:443").unwrap().as_str(), "https://operator.example/");
        assert!(is_uuid("0b6f7c3e-8d1a-4c2b-9e4f-1a2b3c4d5e6f"));
        assert!(!is_uuid("not-a-uuid"));
    }

    #[test]
    fn device_key_is_stable_and_hashed() {
        let first = device_key().unwrap();
        assert_eq!(first, device_key().unwrap());
        assert_eq!(first.len(), 64);
        assert!(!first.contains('-'), "the raw UUID never leaves the Mac");
    }
}
