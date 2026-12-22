//! Open at login through SMAppService.mainApp (macOS 13+). The app itself becomes a
//! login item in System Settings → General → Login Items; no LaunchAgent or helper.
//! macOS stores the choice, so it survives reinstalls to the same path and signature.

#[cfg(target_os = "macos")]
mod platform {
    use objc2::{class, msg_send, runtime::AnyObject};
    use objc2_foundation::NSString;

    #[link(name = "ServiceManagement", kind = "framework")]
    extern "C" {}

    fn service() -> *mut AnyObject {
        unsafe { msg_send![class!(SMAppService), mainAppService] }
    }

    /// SMAppServiceStatus: 0 not registered, 1 enabled, 2 requires approval, 3 not found.
    /// A main app that was never registered can report "not found"; register() still works,
    /// so the UI treats it as off and surfaces any real registration error.
    pub fn status() -> &'static str {
        let status: isize = unsafe { msg_send![service(), status] };
        match status {
            1 => "enabled",
            2 => "requiresApproval",
            3 => "notFound",
            _ => "disabled",
        }
    }

    pub fn set(enabled: bool) -> Result<(), String> {
        let mut error: *mut AnyObject = std::ptr::null_mut();
        let ok: bool = unsafe {
            if enabled { msg_send![service(), registerAndReturnError: &mut error] }
            else { msg_send![service(), unregisterAndReturnError: &mut error] }
        };
        if ok { return Ok(()); }
        let message = if error.is_null() { "Unknown error".to_string() } else {
            let text: *mut NSString = unsafe { msg_send![error, localizedDescription] };
            unsafe { text.as_ref() }.map(|t| t.to_string()).unwrap_or_else(|| "Unknown error".into())
        };
        Err(format!("Could not change Open at login: {message}"))
    }

    pub fn open_settings() {
        let _: () = unsafe { msg_send![class!(SMAppService), openSystemSettingsLoginItems] };
    }
}

#[cfg(not(target_os = "macos"))]
mod platform {
    pub fn status() -> &'static str { "notFound" }
    pub fn set(_: bool) -> Result<(), String> { Err("Open at login requires macOS".into()) }
    pub fn open_settings() {}
}

#[tauri::command]
pub fn login_item_status(window: tauri::Window) -> Result<String, String> {
    if window.label() != "main" { return Err("Available only in Operator settings".into()); }
    Ok(platform::status().into())
}

/// Returns the resulting status. "requiresApproval" means the user must allow Operator in
/// System Settings → Login Items; that page is opened for them.
#[tauri::command]
pub fn set_login_item(window: tauri::Window, enabled: bool) -> Result<String, String> {
    if window.label() != "main" { return Err("Available only in Operator settings".into()); }
    platform::set(enabled)?;
    let status = platform::status();
    if enabled && status == "requiresApproval" { platform::open_settings(); }
    Ok(status.into())
}
