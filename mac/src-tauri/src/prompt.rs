//! The website approval prompt: a CFUserNotification alert.
//!
//! macOS's UserNotificationCenter agent draws it, above other apps' windows, whether or not
//! Operator is active. An alert of Operator's own (NSAlert or a window) would need Operator to become
//! the active app, and since macOS 14 activation is a request the system may refuse while the
//! person works in their browser. The alert runs on the request's own thread with a timeout,
//! so it never blocks Operator's main thread, and it needs no permission (unlike notification
//! banners, which Focus and the notification settings can hide). It has no default button,
//! so a Return typed into the browser cannot approve anything.

use crate::origins::{Answer, Ask};
use core_foundation::{
    base::{CFType, TCFType},
    dictionary::CFDictionary,
    string::{CFString, CFStringRef},
    url::CFURL,
};
use std::{ffi::c_void, sync::Mutex, time::Duration};

type NotificationRef = *mut c_void;
#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    fn CFUserNotificationCreate(allocator: *const c_void, timeout: f64, flags: usize, error: *mut i32, dictionary: *const c_void) -> NotificationRef;
    fn CFUserNotificationReceiveResponse(notification: NotificationRef, timeout: f64, flags: *mut usize) -> i32;
    fn CFUserNotificationCancel(notification: NotificationRef) -> i32;
    fn CFRelease(object: *const c_void);
    static kCFUserNotificationAlertHeaderKey: CFStringRef;
    static kCFUserNotificationAlertMessageKey: CFStringRef;
    static kCFUserNotificationDefaultButtonTitleKey: CFStringRef;
    static kCFUserNotificationAlternateButtonTitleKey: CFStringRef;
    static kCFUserNotificationOtherButtonTitleKey: CFStringRef;
    static kCFUserNotificationIconURLKey: CFStringRef;
}
const NO_DEFAULT_BUTTON: usize = 1 << 5;
const STOP_ALERT_LEVEL: usize = 0;

/// The open alert, so turning the API off can close it. Stored as an address.
static OPEN: Mutex<usize> = Mutex::new(0);

/// The prompt's text: (header, message, buttons). Buttons: always allow, deny, and allow the
/// site when the host has one.
pub fn text(ask: &Ask, product: &str) -> (String, String, Vec<String>) {
    let header = format!("Allow {} to use {product}?", ask.host);
    let message = format!(
        "{} wants to {}.\n\nAn allowed website can start and stop dictation, paste the text and read {product}'s status. You can remove it in {product} → Settings → Local API.",
        ask.origin, ask.action
    );
    let mut buttons = vec!["Always allow".to_string(), "Deny".to_string()];
    if let Some(site) = &ask.site {
        buttons.push(format!("Allow all of {site}"));
    }
    (header, message, buttons)
}

/// Shows the alert and waits for the answer, at most `timeout`. Debug builds and builds with the
/// `test-hooks` feature answer from `OPERATOR_TEST_PROMPT` (allow, site or deny) without showing
/// anything; shipped builds ignore it, so an environment variable can never approve a website.
pub fn ask(ask: &Ask, timeout: Duration) -> Answer {
    let test = if cfg!(any(debug_assertions, feature = "test-hooks")) { std::env::var("OPERATOR_TEST_PROMPT").ok() } else { None };
    if let Some(test) = test {
        std::thread::sleep(Duration::from_millis(500));
        return match (test.as_str(), &ask.site) {
            ("allow", _) => Answer::Allow,
            ("site", Some(site)) => Answer::AllowSite(site.clone()),
            ("deny", _) => Answer::Deny,
            _ => Answer::None,
        };
    }
    let (header, message, buttons) = text(ask, crate::PRODUCT);
    let key = |k: CFStringRef| unsafe { CFString::wrap_under_get_rule(k) };
    let mut pairs: Vec<(CFString, CFType)> = unsafe {
        vec![
            (key(kCFUserNotificationAlertHeaderKey), CFString::new(&header).as_CFType()),
            (key(kCFUserNotificationAlertMessageKey), CFString::new(&message).as_CFType()),
            (key(kCFUserNotificationDefaultButtonTitleKey), CFString::new(&buttons[0]).as_CFType()),
            (key(kCFUserNotificationAlternateButtonTitleKey), CFString::new(&buttons[1]).as_CFType()),
        ]
    };
    if let Some(site_button) = buttons.get(2) {
        pairs.push((key(unsafe { kCFUserNotificationOtherButtonTitleKey }), CFString::new(site_button).as_CFType()));
    }
    // The app's icon: Contents/MacOS/<binary> → Contents/Resources/icon.icns.
    if let Some(icon) = std::env::current_exe().ok().and_then(|exe| Some(exe.parent()?.parent()?.join("Resources/icon.icns"))).filter(|p| p.exists()) {
        if let Some(url) = CFURL::from_path(&icon, false) {
            pairs.push((key(unsafe { kCFUserNotificationIconURLKey }), url.as_CFType()));
        }
    }
    let dictionary = CFDictionary::from_CFType_pairs(&pairs);
    let mut error = 0;
    let notification = unsafe {
        CFUserNotificationCreate(std::ptr::null(), timeout.as_secs_f64(), NO_DEFAULT_BUTTON | STOP_ALERT_LEVEL, &mut error, dictionary.as_concrete_TypeRef() as *const c_void)
    };
    if notification.is_null() {
        eprintln!("Website prompt could not open (error {error}).");
        return Answer::None;
    }
    *OPEN.lock().unwrap() = notification as usize;
    let mut flags = 0usize;
    let result = unsafe { CFUserNotificationReceiveResponse(notification, timeout.as_secs_f64() + 1.0, &mut flags) };
    {
        // Under the lock, so cancel() never touches a released alert.
        let mut open = OPEN.lock().unwrap();
        *open = 0;
        unsafe { CFRelease(notification as *const c_void) };
    }
    if result != 0 {
        return Answer::None;
    }
    match flags & 3 {
        0 => Answer::Allow,
        1 => Answer::Deny,
        2 => ask.site.clone().map_or(Answer::None, Answer::AllowSite),
        _ => Answer::None,
    }
}

/// Closes the open alert (the Local API was turned off); its requests then get 403.
pub fn cancel() {
    let open = OPEN.lock().unwrap();
    if *open != 0 {
        unsafe { CFUserNotificationCancel(*open as NotificationRef) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn the_prompt_names_the_origin_the_action_and_the_site() {
        let ask = Ask { origin: "http://foo.abc.test:8000".into(), host: "foo.abc.test".into(), action: "start dictation".into(), site: Some("abc.test".into()) };
        let (header, message, buttons) = text(&ask, "Operator");
        assert_eq!(header, "Allow foo.abc.test to use Operator?");
        assert!(message.starts_with("http://foo.abc.test:8000 wants to start dictation."));
        assert_eq!(buttons, ["Always allow", "Deny", "Allow all of abc.test"]);
        let local = Ask { origin: "http://localhost:8000".into(), host: "localhost".into(), action: "read the status".into(), site: None };
        assert_eq!(text(&local, "Operator Dev").2, ["Always allow", "Deny"]);
    }
}
