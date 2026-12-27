//! Which websites may use the Local API (see AGENTS.md, HTTP API contract).
//!
//! A browser request names its page in the `Origin` header. Operator lets it in when the origin
//! matches the allowed list. An unknown origin is held while Operator asks (`Gate::admit`): one
//! prompt at a time, concurrent requests from that origin join it, a denial lasts until Operator
//! quits. Entries are exact origins (`http://myapp.test:8000`), hosts (`myapp.test`, any
//! scheme and port) or leading-wildcard patterns (`*.test`, `https://*.abc.test:8443`).

use serde::Serialize;
use std::{
    collections::HashSet,
    sync::{Arc, Condvar, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

/// Suffixes shared by many owners (not exhaustive): `*.co.uk` or `*.github.io` would let
/// strangers in, so they count as top-level here.
const SHARED_SUFFIXES: &[&str] = &[
    "github.io", "netlify.app", "vercel.app", "pages.dev", "workers.dev", "web.app", "firebaseapp.com",
    "herokuapp.com", "azurewebsites.net", "cloudfront.net", "ngrok.io", "ngrok-free.app", "ngrok.app",
    "trycloudflare.com", "onrender.com", "fly.dev", "glitch.me", "repl.co", "home.arpa",
];
/// Second-level labels that make `<label>.<country>` a registry suffix (co.uk, com.au, ...).
const COUNTRY_SECOND_LEVEL: &[&str] = &["co", "com", "net", "org", "gov", "edu", "ac", "ne", "or", "go", "gob", "mil", "ltd", "plc"];

fn default_port(scheme: &str) -> u16 {
    if scheme == "https" { 443 } else { 80 }
}
fn is_ip(host: &str) -> bool {
    host.starts_with('[') || host.parse::<std::net::Ipv4Addr>().is_ok()
}
fn valid_name(host: &str) -> bool {
    !host.is_empty()
        && host.len() <= 253
        && host.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
        })
}
fn valid_host(host: &str) -> bool {
    if let Some(inner) = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')) {
        return inner.parse::<std::net::Ipv6Addr>().is_ok();
    }
    valid_name(host)
}
/// Splits `host[:port]`, with IPv6 hosts in brackets.
fn split_port(text: &str) -> Result<(&str, Option<u16>), String> {
    let (host, port) = if text.starts_with('[') {
        match text.find(']') {
            Some(end) => match &text[end + 1..] {
                "" => (&text[..=end], None),
                rest => (&text[..=end], Some(rest.strip_prefix(':').ok_or("Put the port after a colon, as in [::1]:3000.")?)),
            },
            None => return Err("Close the IPv6 address with ].".into()),
        }
    } else {
        match text.rsplit_once(':') {
            Some((host, port)) => (host, Some(port)),
            None => (text, None),
        }
    };
    let port = match port {
        None => None,
        Some(port) => Some(
            port.parse::<u16>().ok().filter(|p| *p > 0 && port.bytes().all(|b| b.is_ascii_digit()))
                .ok_or("The port must be a number from 1 to 65535.")?,
        ),
    };
    Ok((host, port))
}
/// The suffix a host's owner does not control: the last label, or two for `co.uk`,
/// `github.io` and the like.
fn public_suffix_len(labels: &[&str]) -> usize {
    let n = labels.len();
    if n >= 2 {
        let last_two = format!("{}.{}", labels[n - 2], labels[n - 1]);
        let country = labels[n - 1].len() == 2 && labels[n - 1].bytes().all(|b| b.is_ascii_alphabetic());
        if SHARED_SUFFIXES.contains(&last_two.as_str()) || (country && COUNTRY_SECOND_LEVEL.contains(&labels[n - 2])) {
            return 2;
        }
    }
    1
}
/// The site a host belongs to: its domain directly under the public suffix (`foo.abc.test` →
/// `abc.test`). None for single-label hosts (`localhost`), IP addresses and bare suffixes.
pub fn site(host: &str) -> Option<String> {
    if is_ip(host) {
        return None;
    }
    let labels: Vec<&str> = host.split('.').collect();
    let keep = public_suffix_len(&labels) + 1;
    (labels.len() >= keep).then(|| labels[labels.len() - keep..].join("."))
}

/// A browser origin: http or https, a host and a port.
#[derive(Clone, Debug, PartialEq)]
pub struct Origin {
    pub scheme: String,
    pub host: String,
    pub port: u16,
}
impl Origin {
    /// An `Origin` header as browsers send it: `scheme://host[:port]`, nothing else. `null`
    /// and other schemes (extensions, files) are not websites and get None.
    pub fn parse(value: &str) -> Option<Origin> {
        let value = value.trim().to_ascii_lowercase();
        let (scheme, rest) = value.split_once("://")?;
        if !matches!(scheme, "http" | "https") || rest.contains(['/', '?', '#', '@', '*']) {
            return None;
        }
        let (host, port) = split_port(rest).ok()?;
        valid_host(host).then(|| Origin { scheme: scheme.into(), host: host.into(), port: port.unwrap_or(default_port(scheme)) })
    }
}
impl std::fmt::Display for Origin {
    /// The serialized origin, without a default port, as browsers send it.
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        if self.port == default_port(&self.scheme) {
            write!(f, "{}://{}", self.scheme, self.host)
        } else {
            write!(f, "{}://{}:{}", self.scheme, self.host, self.port)
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
enum Host {
    Exact(String),
    /// `*.abc.test`: any host ending in `.abc.test`, at any depth, not `abc.test` itself.
    Under(String),
}
/// One allowed-list entry. A missing scheme means http and https; a missing port any port,
/// except in an exact origin (`http://myapp.test` is port 80, as in the browser's origin).
#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    scheme: Option<String>,
    host: Host,
    port: Option<u16>,
}
impl Entry {
    pub fn parse(text: &str) -> Result<Entry, String> {
        let text = text.trim().to_ascii_lowercase();
        let text = text.strip_suffix('/').unwrap_or(&text);
        if text.is_empty() {
            return Err("Enter a website, such as http://myapp.test:8000 or *.test.".into());
        }
        if text == "null" {
            return Err("null is not a website. Pages without an origin (sandboxed frames, files) are never allowed.".into());
        }
        let (scheme, rest) = match text.split_once("://") {
            Some((scheme, rest)) if matches!(scheme, "http" | "https") => (Some(scheme.to_string()), rest),
            Some(_) => return Err("Only http and https websites can use the Local API.".into()),
            None => (None, text),
        };
        if rest.contains(['/', '?', '#', '@']) {
            return Err("Enter only the scheme, host and port, without a path.".into());
        }
        let (host, port) = split_port(rest)?;
        if host == "*" || host == "*." {
            return Err("* would allow every website. Use a pattern such as *.test or *.example.com.".into());
        }
        let host = match host.strip_prefix("*.") {
            Some(suffix) => {
                if suffix.contains('*') || !valid_name(suffix) {
                    return Err("Only a leading *. wildcard is supported, as in *.test or *.abc.test.".into());
                }
                let labels: Vec<&str> = suffix.split('.').collect();
                if labels.last().is_some_and(|label| label.bytes().all(|b| b.is_ascii_digit())) {
                    return Err("Wildcards do not work with IP addresses.".into());
                }
                // Any domain ending is allowed: entries are added by hand in
                // Settings, so the user decides how wide a pattern is.
                Host::Under(suffix.into())
            }
            None if host.contains('*') => return Err("Only a leading *. wildcard is supported, as in *.test or *.abc.test.".into()),
            None if valid_host(host) => Host::Exact(host.into()),
            None => return Err(format!("{host} is not a valid host name.")),
        };
        let port = match (&scheme, &host) {
            (Some(scheme), Host::Exact(_)) => Some(port.unwrap_or(default_port(scheme))),
            _ => port,
        };
        Ok(Entry { scheme, host, port })
    }
    pub fn matches(&self, origin: &Origin) -> bool {
        self.scheme.as_ref().is_none_or(|s| *s == origin.scheme)
            && self.port.is_none_or(|p| p == origin.port)
            && match &self.host {
                Host::Exact(host) => *host == origin.host,
                Host::Under(suffix) => origin.host.strip_suffix(suffix.as_str()).is_some_and(|head| head.len() > 1 && head.ends_with('.')),
            }
    }
    /// What the entry covers, for Settings.
    pub fn describe(&self) -> String {
        if let (Some(_), Host::Exact(_), Some(_)) = (&self.scheme, &self.host, self.port) {
            return "This website only".into();
        }
        let sites = match &self.host {
            Host::Exact(_) => "Only this host".to_string(),
            Host::Under(suffix) if !suffix.contains('.') => format!("Every site under .{suffix}"),
            Host::Under(suffix) => format!("Sites under .{suffix}, not {suffix} itself"),
        };
        let schemes = self.scheme.as_ref().map_or("http and https".to_string(), |s| format!("{s} only"));
        let ports = self.port.map_or("any port".to_string(), |p| format!("port {p}"));
        format!("{sites} · {schemes} · {ports}")
    }
}
impl std::fmt::Display for Entry {
    /// The canonical text, stored in control.json.
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        if let Some(scheme) = &self.scheme {
            write!(f, "{scheme}://")?;
        }
        match &self.host {
            Host::Exact(host) => write!(f, "{host}")?,
            Host::Under(suffix) => write!(f, "*.{suffix}")?,
        }
        match (self.port, &self.scheme, &self.host) {
            (Some(port), Some(scheme), Host::Exact(_)) if port == default_port(scheme) => Ok(()),
            (Some(port), ..) => write!(f, ":{port}"),
            (None, ..) => Ok(()),
        }
    }
}

/// What the person chose in the prompt.
#[derive(Clone, Debug, PartialEq)]
pub enum Answer {
    /// Allow this exact origin.
    Allow,
    /// Allow the whole site: `abc.test` and `*.abc.test`.
    AllowSite(String),
    Deny,
    /// Timed out or dismissed.
    None,
}
/// The prompt's content.
#[derive(Clone, Debug)]
pub struct Ask {
    pub origin: String,
    pub host: String,
    /// What the request wants, e.g. "start dictation".
    pub action: String,
    /// The site for "Allow all of <site>", when the host has a domain above its suffix.
    pub site: Option<String>,
}
/// Why a website was refused.
#[derive(Debug, PartialEq)]
pub enum Refusal {
    /// `null`, another scheme or a malformed origin.
    NotWebsite,
    /// Not on the list, and asking is off.
    NotAllowed,
    /// Another website's prompt is open.
    Busy,
    Denied,
    TimedOut,
}
impl Refusal {
    pub fn body(&self, origin: &str, product: &str, timeout: Duration) -> serde_json::Value {
        let settings = format!("{product} → Settings → Local API");
        let (error, message) = match self {
            Refusal::NotWebsite => ("origin_not_allowed", format!("{product} answers only http and https websites. Pages without an origin (null) are never allowed.")),
            Refusal::NotAllowed => ("origin_not_allowed", format!("This website is not allowed. Allow it in {settings}.")),
            Refusal::Busy => ("origin_not_allowed", format!("{product} is asking about another website. Try again in a moment, or allow this website in {settings}.")),
            Refusal::Denied => ("origin_denied", format!("This website was denied in {product}. Allow it in {settings}.")),
            Refusal::TimedOut => ("approval_timed_out", format!("Timed out waiting for approval in {product} ({} seconds). Try again, or allow this website in {settings}.", timeout.as_secs())),
        };
        serde_json::json!({"error": error, "origin": origin, "message": message})
    }
}
/// One origin's recent requests, for Settings → Local API.
#[derive(Clone, Debug, Serialize)]
pub struct Activity {
    pub origin: String,
    /// Milliseconds since 1970.
    pub last: u64,
    pub count: u64,
    /// allowed, token, waiting, denied or blocked (the last outcome).
    pub outcome: &'static str,
    pub action: String,
}
const ACTIVITY_LIMIT: usize = 30;

pub type Prompter = Arc<dyn Fn(&Ask, Duration) -> Answer + Send + Sync>;
pub type Saver = Arc<dyn Fn() -> Result<(), String> + Send + Sync>;

struct Pending {
    answer: Mutex<Option<Answer>>,
    done: Condvar,
}
struct State {
    entries: Vec<Entry>,
    ask: bool,
    timeout: Duration,
    /// Denied origins and their sites, until Operator quits.
    denied: HashSet<String>,
    denied_sites: HashSet<String>,
    /// The open prompt: its origin and answer slot.
    open: Option<(String, Arc<Pending>)>,
    activity: Vec<Activity>,
}
pub struct Gate {
    state: Mutex<State>,
    prompter: Mutex<Prompter>,
    saver: Mutex<Saver>,
}
impl Default for Gate {
    fn default() -> Self {
        Gate {
            state: Mutex::new(State {
                entries: vec![],
                ask: true,
                timeout: Duration::from_secs(60),
                denied: HashSet::new(),
                denied_sites: HashSet::new(),
                open: None,
                activity: vec![],
            }),
            prompter: Mutex::new(Arc::new(|_: &Ask, _| Answer::None)),
            saver: Mutex::new(Arc::new(|| Ok(()))),
        }
    }
}
fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}
impl State {
    fn allows(&self, origin: &Origin) -> bool {
        self.entries.iter().any(|entry| entry.matches(origin))
    }
    fn record(&mut self, origin: &str, outcome: &'static str, action: &str, count: bool) {
        let last = now_ms();
        if let Some(index) = self.activity.iter().position(|a| a.origin == origin) {
            let mut item = self.activity.remove(index);
            item.last = last;
            item.count += count as u64;
            item.outcome = outcome;
            item.action = action.into();
            self.activity.insert(0, item);
        } else {
            self.activity.insert(0, Activity { origin: origin.into(), last, count: 1, outcome, action: action.into() });
            self.activity.truncate(ACTIVITY_LIMIT);
        }
    }
    fn add(&mut self, entry: Entry) -> bool {
        if self.entries.contains(&entry) {
            return false;
        }
        self.entries.push(entry);
        true
    }
}
impl Gate {
    pub fn configure(&self, prompter: Prompter, saver: Saver) {
        *self.prompter.lock().unwrap() = prompter;
        *self.saver.lock().unwrap() = saver;
    }
    /// The saved list and switch (control.json). Unreadable entries are skipped.
    pub fn load(&self, allowed: &[String], ask: bool) {
        let mut state = self.state.lock().unwrap();
        state.entries = allowed.iter().filter_map(|text| Entry::parse(text).ok()).collect();
        state.ask = ask;
    }
    pub fn settings(&self) -> (Vec<String>, bool) {
        let state = self.state.lock().unwrap();
        (state.entries.iter().map(|e| e.to_string()).collect(), state.ask)
    }
    pub fn timeout(&self) -> Duration {
        self.state.lock().unwrap().timeout
    }
    #[cfg(test)]
    pub fn set_timeout(&self, timeout: Duration) {
        self.state.lock().unwrap().timeout = timeout;
    }
    pub fn set_ask(&self, ask: bool) -> Result<(), String> {
        self.state.lock().unwrap().ask = ask;
        self.save()
    }
    /// Adds an entry from Settings; returns its canonical text.
    pub fn add(&self, text: &str) -> Result<String, String> {
        let entry = Entry::parse(text)?;
        let canonical = entry.to_string();
        if !self.state.lock().unwrap().add(entry) {
            return Err(format!("{canonical} is already in the list."));
        }
        self.save()?;
        Ok(canonical)
    }
    pub fn remove(&self, text: &str) -> Result<(), String> {
        let removed = {
            let mut state = self.state.lock().unwrap();
            let before = state.entries.len();
            state.entries.retain(|e| e.to_string() != text);
            state.entries.len() != before
        };
        if removed { self.save() } else { Ok(()) }
    }
    /// The allowed list with descriptions, and recent activity, newest first.
    pub fn overview(&self) -> serde_json::Value {
        let state = self.state.lock().unwrap();
        let allowed: Vec<_> = state.entries.iter().map(|e| serde_json::json!({"entry": e.to_string(), "detail": e.describe()})).collect();
        serde_json::json!({"allowed": allowed, "ask": state.ask, "activity": state.activity, "timeoutSeconds": state.timeout.as_secs()})
    }
    fn save(&self) -> Result<(), String> {
        let saver = self.saver.lock().unwrap().clone();
        saver()
    }
    /// An origin already on the list, without asking (requests Operator would refuse anyway).
    pub fn check(&self, header: &str) -> Result<String, Refusal> {
        let origin = Origin::parse(header).ok_or(Refusal::NotWebsite)?;
        if self.state.lock().unwrap().allows(&origin) { Ok(origin.to_string()) } else { Err(Refusal::NotAllowed) }
    }
    /// A request that carried a valid token (allowed whatever its origin).
    pub fn note_token(&self, header: &str, action: &str) {
        if let Some(origin) = Origin::parse(header) {
            self.state.lock().unwrap().record(&origin.to_string(), "token", action, true);
        }
    }
    /// Lets a browser request in, or says why not. An unknown origin waits for the prompt (up
    /// to the timeout) when asking is on. Returns the serialized origin for CORS.
    pub fn admit(self: &Arc<Self>, header: &str, action: &str) -> Result<String, Refusal> {
        let origin = Origin::parse(header).ok_or(Refusal::NotWebsite)?;
        let key = origin.to_string();
        let site = site(&origin.host);
        let (pending, timeout) = {
            let mut state = self.state.lock().unwrap();
            if state.allows(&origin) {
                state.record(&key, "allowed", action, true);
                return Ok(key);
            }
            if state.denied.contains(&key) || site.as_ref().is_some_and(|s| state.denied_sites.contains(s)) {
                state.record(&key, "denied", action, true);
                return Err(Refusal::Denied);
            }
            if !state.ask {
                state.record(&key, "blocked", action, true);
                return Err(Refusal::NotAllowed);
            }
            let pending = match &state.open {
                Some((open, pending)) if *open == key => pending.clone(),
                Some(_) => {
                    state.record(&key, "blocked", action, true);
                    return Err(Refusal::Busy);
                }
                None => {
                    let pending = Arc::new(Pending { answer: Mutex::new(None), done: Condvar::new() });
                    state.open = Some((key.clone(), pending.clone()));
                    let ask = Ask { origin: key.clone(), host: origin.host.clone(), action: action.into(), site: site.clone() };
                    self.spawn_prompt(ask, origin.clone(), pending.clone(), state.timeout);
                    pending
                }
            };
            state.record(&key, "waiting", action, true);
            (pending, state.timeout)
        };
        let deadline = Instant::now() + timeout;
        let mut answer = pending.answer.lock().unwrap();
        while answer.is_none() {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            answer = pending.done.wait_timeout(answer, left).unwrap().0;
        }
        let answer = answer.clone();
        let mut state = self.state.lock().unwrap();
        match answer {
            Some(Answer::Allow | Answer::AllowSite(_)) => {
                state.record(&key, "allowed", action, false);
                Ok(key)
            }
            Some(Answer::Deny) => {
                state.record(&key, "denied", action, false);
                Err(Refusal::Denied)
            }
            _ => {
                state.record(&key, "blocked", action, false);
                Err(Refusal::TimedOut)
            }
        }
    }
    fn spawn_prompt(self: &Arc<Self>, ask: Ask, origin: Origin, pending: Arc<Pending>, timeout: Duration) {
        let gate = self.clone();
        let prompter = self.prompter.lock().unwrap().clone();
        std::thread::spawn(move || {
            let answer = prompter(&ask, timeout);
            let changed = {
                let mut state = gate.state.lock().unwrap();
                let key = origin.to_string();
                let changed = match &answer {
                    Answer::Allow => state.add(Entry { scheme: Some(origin.scheme.clone()), host: Host::Exact(origin.host.clone()), port: Some(origin.port) }),
                    Answer::AllowSite(site) => {
                        let host = state.add(Entry { scheme: None, host: Host::Exact(site.clone()), port: None });
                        state.add(Entry { scheme: None, host: Host::Under(site.clone()), port: None }) || host
                    }
                    Answer::Deny => {
                        state.denied.insert(key.clone());
                        if let Some(site) = &ask.site {
                            state.denied_sites.insert(site.clone());
                        }
                        false
                    }
                    Answer::None => false,
                };
                if state.open.as_ref().is_some_and(|(open, _)| *open == key) {
                    state.open = None;
                }
                changed
            };
            if changed {
                if let Err(error) = gate.save() {
                    eprintln!("Could not save the allowed websites: {error}");
                }
            }
            *pending.answer.lock().unwrap() = Some(answer);
            pending.done.notify_all();
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn origin(text: &str) -> Origin {
        Origin::parse(text).unwrap_or_else(|| panic!("{text}"))
    }
    fn allows(entry: &str, origin_text: &str) -> bool {
        Entry::parse(entry).unwrap().matches(&origin(origin_text))
    }
    #[test]
    fn origins_parse_like_browsers_send_them() {
        assert_eq!(origin("http://MyApp.test:8000").to_string(), "http://myapp.test:8000");
        assert_eq!(origin("https://myapp.test:443").to_string(), "https://myapp.test");
        assert_eq!(origin("http://myapp.test").port, 80);
        assert_eq!(origin("http://[::1]:3000").host, "[::1]");
        assert_eq!(origin("http://127.0.0.1:5173").port, 5173);
        for bad in ["null", "", "file://", "chrome-extension://abcdef", "http://a.test/path", "http://a.test:0", "http://a.test:99999", "http://user@a.test", "http://*.test", "ftp://a.test", "http://", "http://a..test"] {
            assert!(Origin::parse(bad).is_none(), "{bad}");
        }
    }
    #[test]
    fn exact_origins_match_scheme_host_and_port() {
        assert!(allows("http://myapp.test:8000", "http://myapp.test:8000"));
        assert!(!allows("http://myapp.test:8000", "http://myapp.test:8001"));
        assert!(!allows("http://myapp.test:8000", "https://myapp.test:8000"));
        assert!(!allows("http://myapp.test:8000", "http://other.test:8000"));
        assert!(!allows("http://myapp.test:8000", "http://x.myapp.test:8000"));
        // No port in an exact origin: the scheme's default, as the browser serializes it.
        assert!(allows("http://myapp.test", "http://myapp.test"));
        assert!(!allows("http://myapp.test", "http://myapp.test:8000"));
        assert!(allows("https://myapp.test/", "https://myapp.test:443"));
        assert!(allows("http://[::1]:3000", "http://[::1]:3000"));
    }
    #[test]
    fn hosts_without_a_scheme_take_any_scheme_and_port() {
        assert!(allows("myapp.test", "http://myapp.test:8000"));
        assert!(allows("myapp.test", "https://myapp.test"));
        assert!(!allows("myapp.test", "http://x.myapp.test"));
        assert!(allows("myapp.test:8000", "https://myapp.test:8000"));
        assert!(!allows("myapp.test:8000", "https://myapp.test:8001"));
        assert!(allows("localhost", "http://localhost:5173"));
    }
    #[test]
    fn wildcards_match_any_depth_below_but_not_the_domain_itself() {
        assert!(allows("*.test", "http://tool.test"));
        assert!(allows("*.test", "https://a.b.tool.test:8443"));
        assert!(allows("*.abc.test", "http://x.abc.test"));
        assert!(allows("*.abc.test", "http://y.x.abc.test:3000"));
        assert!(!allows("*.abc.test", "http://abc.test"));
        assert!(!allows("*.abc.test", "http://xabc.test"));
        assert!(!allows("*.abc.test", "http://abc.test.evil.com"));
        assert!(!allows("*.test", "http://test"));
        assert!(!allows("*.test", "http://tool.testing"));
        // Scheme and port narrow a pattern.
        assert!(allows("https://*.test", "https://tool.test:8443"));
        assert!(!allows("https://*.test", "http://tool.test"));
        assert!(allows("*.test:8000", "http://tool.test:8000"));
        assert!(!allows("*.test:8000", "http://tool.test:8001"));
        assert!(!allows("http://*.test:8000", "https://tool.test:8000"));
        assert!(allows("*.example.com", "https://app.example.com"));
        assert!(allows("*.localhost", "http://tool.localhost:3000"));
        assert!(allows("*.home.arpa", "http://nas.home.arpa"));
    }
    #[test]
    fn unsafe_patterns_are_refused_with_a_reason() {
        for (text, reason) in [
            ("*", "every website"),
            ("http://*", "every website"),
            ("*.0.1", "IP addresses"),
            ("foo.*.test", "leading"),
            ("*foo.test", "leading"),
            ("*.*.test", "leading"),
            ("null", "never allowed"),
            ("", "Enter a website"),
            ("ftp://a.test", "http and https"),
            ("chrome-extension://abc", "http and https"),
            ("http://a.test/path", "without a path"),
            ("a.test:http", "port"),
            ("a.test:70000", "port"),
            ("bad host.test", "valid host"),
        ] {
            let error = Entry::parse(text).unwrap_err();
            assert!(error.contains(reason), "{text}: {error}");
        }
        for text in ["*.test", "*.corp", "*.com", "*.nl", "https://*.dev", "*.co.uk", "*.github.io", "*.arpa", "*.localhost", "*.local", "*.internal", "*.lan", "*.home.arpa", "*.abc.test", "*.example.com", "*.example.co.uk", "*.abc.github.io"] {
            assert!(Entry::parse(text).is_ok(), "{text}");
        }
    }
    #[test]
    fn entries_are_stored_in_one_canonical_form() {
        for (text, canonical) in [
            ("HTTP://MyApp.Test:8000/", "http://myapp.test:8000"),
            ("https://myapp.test:443", "https://myapp.test"),
            ("http://myapp.test", "http://myapp.test"),
            (" *.Test ", "*.test"),
            ("https://*.test:8443", "https://*.test:8443"),
            ("myapp.test:80", "myapp.test:80"),
        ] {
            assert_eq!(Entry::parse(text).unwrap().to_string(), canonical);
            assert_eq!(Entry::parse(canonical).unwrap(), Entry::parse(text).unwrap());
        }
        assert_eq!(Entry::parse("http://myapp.test:8000").unwrap().describe(), "This website only");
        assert_eq!(Entry::parse("*.test").unwrap().describe(), "Every site under .test · http and https · any port");
        assert_eq!(Entry::parse("abc.test:8000").unwrap().describe(), "Only this host · http and https · port 8000");
        assert_eq!(Entry::parse("https://*.abc.test").unwrap().describe(), "Sites under .abc.test, not abc.test itself · https only · any port");
    }
    #[test]
    fn the_site_is_the_domain_above_the_suffix() {
        assert_eq!(site("foo.abc.test").as_deref(), Some("abc.test"));
        assert_eq!(site("abc.test").as_deref(), Some("abc.test"));
        assert_eq!(site("a.b.example.com").as_deref(), Some("example.com"));
        assert_eq!(site("shop.example.co.uk").as_deref(), Some("example.co.uk"));
        assert_eq!(site("me.github.io").as_deref(), Some("me.github.io"));
        assert_eq!(site("nas.home.arpa").as_deref(), Some("nas.home.arpa"));
        for none in ["localhost", "test", "127.0.0.1", "[::1]", "co.uk", "github.io", "home.arpa"] {
            assert_eq!(site(none), None, "{none}");
        }
    }

    type Asked = Arc<Mutex<Vec<Ask>>>;
    /// A gate whose prompt answers `answer` after `delay`, counting prompts.
    fn gate(answer: Answer, delay: Duration) -> (Arc<Gate>, Asked, Arc<Mutex<u32>>) {
        let gate = Arc::new(Gate::default());
        let asked = Arc::new(Mutex::new(vec![]));
        let saved = Arc::new(Mutex::new(0));
        let (a, s) = (asked.clone(), saved.clone());
        gate.configure(
            Arc::new(move |ask: &Ask, timeout| {
                a.lock().unwrap().push(ask.clone());
                std::thread::sleep(delay.min(timeout + Duration::from_millis(50)));
                if delay > timeout { Answer::None } else { answer.clone() }
            }),
            Arc::new(move || { *s.lock().unwrap() += 1; Ok(()) }),
        );
        (gate, asked, saved)
    }
    #[test]
    fn allowing_lets_held_and_joining_requests_through_with_one_prompt() {
        let (gate, asked, saved) = gate(Answer::Allow, Duration::from_millis(150));
        let threads: Vec<_> = (0..3)
            .map(|_| {
                let gate = gate.clone();
                std::thread::spawn(move || gate.admit("http://tool.test:8000", "start dictation"))
            })
            .collect();
        for thread in threads {
            assert_eq!(thread.join().unwrap(), Ok("http://tool.test:8000".into()));
        }
        assert_eq!(asked.lock().unwrap().len(), 1);
        assert_eq!(asked.lock().unwrap()[0].action, "start dictation");
        assert_eq!(asked.lock().unwrap()[0].site.as_deref(), Some("tool.test"));
        assert_eq!(*saved.lock().unwrap(), 1);
        assert_eq!(gate.settings().0, vec!["http://tool.test:8000"]);
        // Now on the list: no new prompt; another port is still unknown.
        assert!(gate.admit("http://tool.test:8000", "read the status").is_ok());
        assert_eq!(asked.lock().unwrap().len(), 1);
        let activity = &gate.overview()["activity"][0];
        assert_eq!(activity["outcome"], "allowed");
        assert_eq!(activity["count"], 4);
    }
    #[test]
    fn allowing_the_site_adds_the_domain_and_its_subdomains() {
        let (gate, asked, _) = gate(Answer::AllowSite("abc.test".into()), Duration::ZERO);
        assert!(gate.admit("http://foo.abc.test:8000", "start dictation").is_ok());
        assert_eq!(asked.lock().unwrap()[0].site.as_deref(), Some("abc.test"));
        assert_eq!(gate.settings().0, vec!["abc.test", "*.abc.test"]);
        for other in ["https://abc.test", "http://bar.abc.test:3000", "http://x.y.abc.test"] {
            assert!(gate.admit(other, "start dictation").is_ok(), "{other}");
        }
        assert_eq!(asked.lock().unwrap().len(), 1);
        // Other sites still ask.
        assert!(gate.admit("http://other.test", "start dictation").is_ok());
        assert_eq!(asked.lock().unwrap().len(), 2);
    }
    #[test]
    fn hosts_without_a_site_offer_no_site_button() {
        let (gate, asked, _) = gate(Answer::Allow, Duration::ZERO);
        for origin in ["http://localhost:8000", "http://127.0.0.1:5173", "http://[::1]:3000"] {
            assert!(gate.admit(origin, "start dictation").is_ok());
        }
        assert!(asked.lock().unwrap().iter().all(|ask| ask.site.is_none()));
    }
    #[test]
    fn denying_is_remembered_for_the_session_including_the_site() {
        let (gate, asked, saved) = gate(Answer::Deny, Duration::from_millis(50));
        assert_eq!(gate.admit("http://tool.abc.test", "start dictation"), Err(Refusal::Denied));
        assert_eq!(gate.admit("http://tool.abc.test", "start dictation"), Err(Refusal::Denied));
        assert_eq!(gate.admit("http://other.abc.test:9000", "start dictation"), Err(Refusal::Denied));
        assert_eq!(asked.lock().unwrap().len(), 1);
        assert_eq!(*saved.lock().unwrap(), 0);
        assert_eq!(gate.overview()["activity"][1]["outcome"], "denied");
        // Allowing it in Settings wins over the denial.
        gate.add("tool.abc.test").unwrap();
        assert!(gate.admit("http://tool.abc.test", "start dictation").is_ok());
    }
    #[test]
    fn no_answer_times_out_and_asks_again_next_time() {
        let (gate, asked, _) = gate(Answer::Allow, Duration::from_secs(10));
        gate.set_timeout(Duration::from_millis(100));
        // The prompt closes on its own thread, after the request gave up. Until then a request joins it.
        let closed = || {
            let deadline = Instant::now() + Duration::from_secs(10);
            while gate.state.lock().unwrap().open.is_some() {
                assert!(Instant::now() < deadline, "the prompt stayed open");
                std::thread::sleep(Duration::from_millis(5));
            }
        };
        let start = Instant::now();
        assert_eq!(gate.admit("http://tool.test", "start dictation"), Err(Refusal::TimedOut));
        assert!(start.elapsed() >= Duration::from_millis(100) && start.elapsed() < Duration::from_secs(2));
        closed();
        assert_eq!(gate.admit("http://tool.test", "start dictation"), Err(Refusal::TimedOut));
        closed();
        assert_eq!(asked.lock().unwrap().len(), 2);
        assert!(gate.settings().0.is_empty());
    }
    #[test]
    fn one_prompt_at_a_time() {
        let (gate, _, _) = gate(Answer::Allow, Duration::from_millis(200));
        let first = { let gate = gate.clone(); std::thread::spawn(move || gate.admit("http://one.test", "start dictation")) };
        std::thread::sleep(Duration::from_millis(50));
        assert_eq!(gate.admit("http://two.test", "start dictation"), Err(Refusal::Busy));
        assert!(first.join().unwrap().is_ok());
        assert!(gate.admit("http://two.test", "start dictation").is_ok());
    }
    #[test]
    fn without_asking_unknown_origins_are_refused_at_once() {
        let (gate, asked, saved) = gate(Answer::Allow, Duration::ZERO);
        gate.set_ask(false).unwrap();
        assert_eq!(*saved.lock().unwrap(), 1);
        assert_eq!(gate.admit("http://tool.test", "start dictation"), Err(Refusal::NotAllowed));
        assert!(asked.lock().unwrap().is_empty());
        gate.add("*.test").unwrap();
        assert!(gate.admit("http://tool.test", "start dictation").is_ok());
    }
    #[test]
    fn opaque_origins_are_never_allowed_or_asked() {
        let (gate, asked, _) = gate(Answer::Allow, Duration::ZERO);
        gate.add("*.test").unwrap();
        for header in ["null", "file://", "chrome-extension://abc", "garbage"] {
            assert_eq!(gate.admit(header, "start dictation"), Err(Refusal::NotWebsite));
        }
        assert!(asked.lock().unwrap().is_empty());
        assert!(gate.overview()["activity"].as_array().unwrap().is_empty());
    }
    #[test]
    fn settings_add_validate_and_remove() {
        let gate = Gate::default();
        assert_eq!(gate.add("HTTP://MyApp.test:8000/"), Ok("http://myapp.test:8000".into()));
        assert!(gate.add("http://myapp.test:8000").unwrap_err().contains("already"));
        assert!(gate.add("*").is_err());
        gate.add("*.test").unwrap();
        assert_eq!(gate.settings().0, vec!["http://myapp.test:8000", "*.test"]);
        gate.remove("http://myapp.test:8000").unwrap();
        assert_eq!(gate.settings().0, vec!["*.test"]);
        // control.json entries that no longer parse are skipped.
        gate.load(&["*".into(), "http://a.test".into()], false);
        assert_eq!(gate.settings(), (vec!["http://a.test".into()], false));
    }
    #[test]
    fn activity_is_capped() {
        let gate = Arc::new(Gate::default());
        gate.add("*.test").unwrap();
        for i in 0..40 {
            gate.admit(&format!("http://site{i}.test"), "read the status").unwrap();
        }
        let activity = gate.overview()["activity"].as_array().unwrap().clone();
        assert_eq!(activity.len(), ACTIVITY_LIMIT);
        assert_eq!(activity[0]["origin"], "http://site39.test");
    }
}
