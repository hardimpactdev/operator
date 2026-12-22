use regex::Regex;

pub fn valid_url(text: &str) -> Option<String> {
    let url = reqwest::Url::parse(text).ok()?;
    if !["http","https"].contains(&url.scheme()) || !url.username().is_empty() || url.password().is_some() { return None; }
    let host=url.host_str()?;
    if !host.contains('.') || host.split('.').any(|part| part.is_empty() || part.starts_with('-') || part.ends_with('-') || !part.chars().all(|c| c.is_ascii_alphanumeric() || c=='-')) { return None; }
    Some(url.to_string())
}

// Enumerate verbatim/spoken domain candidates; never invent a URL. Keep
// suffixes exactly as spoken (.com must not become .nl).
pub fn candidates(text: &str) -> Vec<String> {
    let dots=Regex::new(r"(?i)\s+(?:dot|punt)\s+").unwrap();
    // Whisper sometimes fuses the initial command into a capitalized domain.
    // Offer the separated reading only at the start, never rewrite an explicit URL
    // or a domain following a separate command (e.g. "open openai.com").
    let fused=Regex::new(r"^\s*Open([A-Z][a-zA-Z0-9-]*\.)").unwrap();
    let separated=fused.replace(text,"Open $1");
    let normalized=dots.replace_all(&separated,".");
    let explicit=Regex::new(r#"(?i)https?://[^\s<>\"']+"#).unwrap();
    let domains=Regex::new(r#"(?i)(?:[a-z0-9][a-z0-9-]*\s+){0,5}[a-z0-9][a-z0-9.-]*\s*\.\s*[a-z]{2,24}(?:/[^\s<>\"']*)?"#).unwrap();
    let mut result=vec![];
    for m in explicit.find_iter(&normalized) {
        if let Some(url)=valid_url(m.as_str().trim_end_matches(['.',',','!','?',')'])) { if !result.contains(&url) {result.push(url);} }
    }
    for m in domains.find_iter(&normalized) {
        if m.start()>0 && normalized.as_bytes()[m.start()-1]==b'@' {continue;}
        let words:Vec<_>=m.as_str().split_whitespace().collect();
        for start in 0..words.len() {
            if ["open","go","to","visit","please","navigate","launch","the","website","in","on"].contains(&words[start].to_lowercase().as_str()) {continue;}
            let compact=words[start..].join("");
            if let Some(url)=valid_url(&format!("https://{}",compact.trim_end_matches(['.',',','!','?',')']))) {
                if !result.contains(&url) {result.push(url);}
            }
        }
    }
    result.truncate(24); result
}
/// Web address candidates for the local command rules. They open an address
/// only when it is the sole candidate and the whole spoken address.
#[tauri::command]
pub fn url_candidates(window: tauri::Window, text: String) -> Result<Vec<String>, String> {
    if window.label() != "main" { return Err("Available only in Operator".into()); }
    Ok(if text.len() > 1200 { vec![] } else { candidates(&text) })
}
#[cfg(test)] mod tests {
    use super::*;
    #[test] fn spoken_domains() {
        for (text,url) in [("Open Open Google.com","https://google.com/"),("OpenGoogle.com","https://google.com/"),("open openai.com","https://openai.com/"),("open Dutch Laravel foundation.com","https://dutchlaravelfoundation.com/"),("open Google dot com","https://google.com/"),("Open dutchlaravelfoundation.nl in Chrome","https://dutchlaravelfoundation.nl/")] {
            assert!(candidates(text).contains(&url.into()),"{text}: {:?}",candidates(text));
        }
    }
    #[test] fn command_is_not_part_of_domain() {
        for text in ["Open Google.com", "Open Open Google.com", "OpenGoogle.com"] {
            assert_eq!(candidates(text), vec!["https://google.com/"]);
        }
        assert_eq!(candidates("open openai.com"), vec!["https://openai.com/"]);
    }
    #[test] fn validates_schemes_and_credentials() {
        assert!(valid_url("javascript:alert(1)").is_none());
        assert!(valid_url("file:///etc/passwd").is_none());
        assert!(valid_url("https://user:pass@example.com").is_none());
        assert!(valid_url("https://example.com/docs").is_some());
    }
}
