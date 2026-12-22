import AppKit

/// Opens a web address the user spoke (local command rules), in the default or a named browser.
func openNavigationURL(_ text:String, browserID:String?, layout:String, displayID:String?, requestID:String) {
    navigationPlacementID=requestID
    func fail(_ code:String, _ message:String) {
        guard navigationPlacementID==requestID else{return}
        navigationPlacementID=nil
        emit("navigationPositioned",["requestId":requestID,"status":"failed","code":code,"message":message])
    }
    guard let url=URL(string:text), let scheme=url.scheme?.lowercased(), ["https","http"].contains(scheme),
          let host=url.host, host.contains("."), url.user==nil, url.password==nil else {fail("invalid_url","URL was not a valid web address.");return}
    let browsers=["com.google.Chrome","com.apple.Safari","org.mozilla.firefox","com.microsoft.edgemac","com.brave.Browser","company.thebrowser.Browser","com.operasoftware.Opera"]
    let applicationURL:URL?
    if let browserID {
        guard browsers.contains(browserID) else {fail("unknown_browser","Requested browser is unsupported.");return}
        applicationURL=NSWorkspace.shared.urlForApplication(withBundleIdentifier:browserID)
    } else { applicationURL=NSWorkspace.shared.urlForApplication(toOpen:url) }
    guard let applicationURL else {fail("browser_unavailable","No browser available for this URL.");return}
    let configuration=NSWorkspace.OpenConfiguration(); configuration.activates=true
    NSWorkspace.shared.open([url],withApplicationAt:applicationURL,configuration:configuration) { application,error in
        DispatchQueue.main.async {
            guard navigationPlacementID==requestID else{return}
            guard error==nil, let bundleID=application?.bundleIdentifier else {fail("url_dispatch_failed","Browser did not accept the URL.");return}
            positionNavigationWindow(bundleID:bundleID,layout:layout,requestID:requestID,displayID:displayID)
        }
    }
}

/// Opens a link the user saved as a custom routine trigger (for example conn://…).
/// Spoken web addresses go through openNavigationURL instead (http/https only).
func openCustomLink(_ text:String, requestID:String) {
    navigationPlacementID=requestID
    func fail(_ code:String, _ message:String) {
        guard navigationPlacementID==requestID else{return}
        navigationPlacementID=nil
        emit("navigationPositioned",["requestId":requestID,"status":"failed","code":code,"message":message])
    }
    guard let url=URL(string:text), let scheme=url.scheme?.lowercased(),
          !["file","javascript","data","about","blob","vbscript"].contains(scheme) else {fail("invalid_link","Link is not a supported URL.");return}
    guard let handler=NSWorkspace.shared.urlForApplication(toOpen:url) else {fail("no_handler","No app is registered to open \(scheme): links.");return}
    let configuration=NSWorkspace.OpenConfiguration(); configuration.activates=true
    NSWorkspace.shared.open([url],withApplicationAt:handler,configuration:configuration) { application,error in
        DispatchQueue.main.async {
            guard navigationPlacementID==requestID else{return}
            guard error==nil, let bundleID=application?.bundleIdentifier else {fail("link_dispatch_failed","The app did not accept the link.");return}
            // Success means the handling app is frontmost; whether it acted on the link is not observable here.
            positionNavigationWindow(bundleID:bundleID,layout:"none",requestID:requestID)
        }
    }
}
