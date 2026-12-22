#[derive(Clone)]
pub struct Display {
    pub id: String,
    pub name: String,
    pub primary: bool,
    /// The Mac's own screen (CGDisplayIsBuiltin), whatever its localized name.
    pub builtin: bool,
    pub contains_pointer: bool,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}
extern "C" {
    fn CGDisplayIsBuiltin(display: u32) -> u32;
}
pub async fn connected(app: tauri::AppHandle) -> Result<Vec<Display>, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let (tx, rx) = std::sync::mpsc::channel();
        app.run_on_main_thread(move || {
            use objc2::{class, msg_send, runtime::AnyObject};
            use objc2_foundation::{NSPoint, NSRect, NSString};
            let result = unsafe {
                let pointer: NSPoint = msg_send![class!(NSEvent), mouseLocation];
                let screens: *mut AnyObject = msg_send![class!(NSScreen), screens];
                let count: usize = msg_send![screens, count];
                let key = NSString::from_str("NSScreenNumber");
                let mut displays = vec![];
                for i in 0..count {
                    let screen: *mut AnyObject = msg_send![screens, objectAtIndex:i];
                    let name: *mut NSString = msg_send![screen, localizedName];
                    let dictionary: *mut AnyObject = msg_send![screen, deviceDescription];
                    let number: *mut AnyObject = msg_send![dictionary, objectForKey:&*key];
                    let id: u32 = msg_send![number, unsignedIntValue];
                    let frame: NSRect = msg_send![screen, frame];
                    displays.push(Display { id:id.to_string(), name:(&*name).to_string(), primary:i==0, builtin:CGDisplayIsBuiltin(id) != 0, contains_pointer: pointer_in_frame(pointer.x, pointer.y, frame.origin.x, frame.origin.y, frame.size.width, frame.size.height), x:frame.origin.x, y:frame.origin.y, width:frame.size.width, height:frame.size.height });
                }
                displays
            };
            let _ = tx.send(result);
        }).map_err(|_| "Could not list displays".to_string())?;
        rx.recv_timeout(std::time::Duration::from_secs(1)).map_err(|_| "Display lookup timed out".to_string())
    }).await.map_err(|_| "Could not list displays".to_string())?
}

fn pointer_in_frame(px: f64, py: f64, x: f64, y: f64, width: f64, height: f64) -> bool {
    px >= x && px < x + width && py >= y && py < y + height
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pointer_uses_appkit_points_and_unambiguous_edges() {
        assert!(pointer_in_frame(-100.0, 100.0, -2560.0, 0.0, 2560.0, 1440.0));
        assert!(!pointer_in_frame(0.0, 100.0, -2560.0, 0.0, 2560.0, 1440.0));
        assert!(pointer_in_frame(0.0, 100.0, 0.0, 0.0, 1512.0, 982.0));
        assert!(pointer_in_frame(100.0, 1100.0, 0.0, 982.0, 3008.0, 1692.0));
        assert!(!pointer_in_frame(100.0, 1100.0, 0.0, 0.0, 1512.0, 982.0));
    }
}
