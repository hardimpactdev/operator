import AppKit
import ApplicationServices

var navigationPlacementID: String?

func layoutFrame(_ layout: String, usable: CGRect, current: CGRect) -> CGRect? {
    let w = usable.width, h = usable.height, x = usable.minX, y = usable.minY
    switch layout {
    case "left_half": return CGRect(x:x,y:y,width:w/2,height:h)
    case "right_half": return CGRect(x:x+w/2,y:y,width:w/2,height:h)
    case "top_half": return CGRect(x:x,y:y,width:w,height:h/2)
    case "bottom_half": return CGRect(x:x,y:y+h/2,width:w,height:h/2)
    case "top_left": return CGRect(x:x,y:y,width:w/2,height:h/2)
    case "top_right": return CGRect(x:x+w/2,y:y,width:w/2,height:h/2)
    case "bottom_left": return CGRect(x:x,y:y+h/2,width:w/2,height:h/2)
    case "bottom_right": return CGRect(x:x+w/2,y:y+h/2,width:w/2,height:h/2)
    case "maximize": return usable
    default: return nil
    }
}

func windowBounds(_ window: AXUIElement) -> CGRect? {
    var p: CFTypeRef?, s: CFTypeRef?
    guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &p) == .success,
          AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &s) == .success,
          let p, let s, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
    var position = CGPoint.zero, size = CGSize.zero
    guard AXValueGetValue(p as! AXValue,.cgPoint,&position), AXValueGetValue(s as! AXValue,.cgSize,&size) else { return nil }
    return CGRect(origin:position,size:size)
}

// Preserve size where possible and relative placement within the work area.
func transferredFrame(_ current: CGRect, from source: CGRect, to destination: CGRect) -> CGRect {
    let width = min(current.width,destination.width), height = min(current.height,destination.height)
    let rx = min(1,max(0,(current.minX-source.minX)/max(1,source.width-current.width)))
    let ry = min(1,max(0,(current.minY-source.minY)/max(1,source.height-current.height)))
    return CGRect(x:destination.minX+rx*(destination.width-width),y:destination.minY+ry*(destination.height-height),width:width,height:height)
}

func boundsMatch(_ actual: CGRect, _ expected: CGRect, tolerance: CGFloat = 6) -> Bool {
    abs(actual.minX-expected.minX) <= tolerance && abs(actual.minY-expected.minY) <= tolerance
        && abs(actual.width-expected.width) <= tolerance && abs(actual.height-expected.height) <= tolerance
}

func positionNavigationWindow(bundleID: String, layout: String, requestID: String, displayID: String? = nil, attempt: Int = 0) {
    guard navigationPlacementID == requestID else { return }
    var observedInitial: [String: Any] = ["focused": false]
    var contextEvidence: [String: String]?
    let placementBackend = "embedded-rectangle-v1"
    func complete(_ status: String, _ code: String, _ message: String, actual: CGRect? = nil, expected: CGRect? = nil, skipped: Bool = false) {
        guard navigationPlacementID == requestID else { return }
        navigationPlacementID = nil
        var fields: [String:Any] = ["requestId":requestID,"status":status,"code":code,"message":message,"skipped":skipped]
        func values(_ r: CGRect) -> [String:CGFloat] { ["x":r.minX,"y":r.minY,"width":r.width,"height":r.height] }
        fields["initialState"] = observedInitial
        fields["adapterVersion"] = "window-placement-v4"
        fields["placementBackend"] = placementBackend
        if let contextEvidence { fields["contextCheck"] = contextEvidence }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID), let bundle = Bundle(url: url) {
            fields["appVersion"] = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        }
        if let actual { fields["actualBounds"] = values(actual) }
        if let expected { fields["expectedBounds"] = values(expected) }
        emit("navigationPositioned", fields)
    }
    // Several apps can share one bundle ID (TinyWeb site wrappers). Take the
    // frontmost instance; a current-window command means the window in use.
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
    let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let target = running.first { $0.processIdentifier == frontmost } ?? running.first
    guard let target, !target.isTerminated,
          target.processIdentifier == NSWorkspace.shared.frontmostApplication?.processIdentifier else {
        if attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { positionNavigationWindow(bundleID:bundleID,layout:layout,requestID:requestID,displayID:displayID,attempt:attempt+1) }
        } else { complete(target == nil ? "failed" : "partial", "app_not_focused", "Requested app did not become active.") }
        return
    }
    observedInitial = ["focused": true]
    // A plain open command is complete only once the requested app is frontmost.
    if layout == "none" && displayID == nil { complete("success", "app_focused", "App is running and active."); return }
    guard AXIsProcessTrusted() else { complete("partial", "accessibility_unavailable", "App opened; window positioning requires Accessibility permission."); return }
    let application = AXUIElementCreateApplication(target.processIdentifier)
    AXUIElementSetMessagingTimeout(application, 0.15)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &value) == .success,
          let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
        if attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { positionNavigationWindow(bundleID:bundleID,layout:layout,requestID:requestID,displayID:displayID,attempt:attempt+1) }
        } else { complete("partial", "window_unavailable", "App opened; no movable window was available.") }
        return
    }
    let window = value as! AXUIElement
    guard let current = windowBounds(window) else { complete("partial", "bounds_unavailable", "App opened; window bounds unavailable."); return }
    observedInitial = ["x":current.minX,"y":current.minY,"width":current.width,"height":current.height]
    let top = NSScreen.screens.first?.frame.maxY ?? 0
    func axFrame(_ frame:CGRect) -> CGRect { CGRect(x:frame.minX,y:top-frame.maxY,width:frame.width,height:frame.height) }
    func owningScreen(_ frame: CGRect) -> NSScreen? {
        NSScreen.screens.max(by: {
            let a = axFrame($0.frame).intersection(frame), b = axFrame($1.frame).intersection(frame)
            return (a.isNull ? 0 : a.width*a.height) < (b.isNull ? 0 : b.width*b.height)
        })
    }
    guard let source = owningScreen(current) else { complete("partial", "display_unavailable", "Display unavailable."); return }
    // "other": of exactly two displays, the one this window is not on.
    let destination = displayID == "other"
        ? (NSScreen.screens.count == 2 ? NSScreen.screens.first { $0 != source } : nil)
        : displayID.flatMap { id in NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.stringValue == id } }
    if displayID != nil && destination == nil { complete("partial", "display_disconnected", "Requested display is no longer connected."); return }
    let screen = destination ?? source
    let desired: CGRect
    if layout == "none" {
        desired = transferredFrame(current, from:axFrame(source.visibleFrame), to:axFrame(screen.visibleFrame))
    } else if let frame = layoutFrame(layout,usable:axFrame(screen.visibleFrame),current:current) {
        desired = frame
    } else { complete("partial", "layout_unavailable", "App opened; layout unavailable."); return }
    if boundsMatch(current, desired) {
        complete("success", "layout_verified", "Window already has the requested bounds.", actual: current, expected: desired, skipped: true)
        return
    }
    let screenID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    func apply() -> (moved: AXError, resized: AXError) {
        embeddedWindowPlacement(application: application, window: window, frame: desired, allowed: {
            guard navigationPlacementID == requestID,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {return false}
            var focused: CFTypeRef?
            return AXUIElementCopyAttributeValue(application,kAXFocusedWindowAttribute as CFString,&focused) == .success
                && focused.map {CFEqual($0,window)} == true
        })
    }
    var applied = apply()
    // Return codes alone are insufficient: some apps clamp sizes while returning success.
    func verify(_ check: Int) {
        guard navigationPlacementID == requestID else { return }
        let appCheck = checkActionContext(dimension: "application", label: "focused app", expected: String(target.processIdentifier), observed: NSWorkspace.shared.frontmostApplication.map { String($0.processIdentifier) })
        guard appCheck.state == .same else {
            contextEvidence = appCheck.evidence
            complete("partial", "context_" + appCheck.state.rawValue, appCheck.detail + " Window verification stopped."); return
        }
        var focusedValue: CFTypeRef?
        let read = AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &focusedValue)
        let identity: String? = read == .success && focusedValue.map { CFGetTypeID($0) == AXUIElementGetTypeID() } == true ? (CFEqual(focusedValue!, window) ? "original" : "other") : nil
        let windowCheck = checkActionContext(dimension: "window", label: "focused window", expected: "original", observed: identity)
        contextEvidence = windowCheck.evidence
        guard windowCheck.state == .same else {
            // macOS tiling briefly removes AXFocusedWindow during animation.
            // Wait without another action; a different known window still stops.
            if windowCheck.state == .unavailable && check < 12 {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { verify(check+1) }
                return
            }
            complete("partial", "context_" + windowCheck.state.rawValue, windowCheck.detail + " Window verification stopped."); return
        }
        let actual = windowBounds(window)
        let actualScreen = actual.flatMap(owningScreen)?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        if let actual, actualScreen == screenID, boundsMatch(actual,desired) {
            complete("success", "layout_verified", "App focus, display and window bounds verified.", actual:actual, expected:desired)
        } else if check < 12 {
            // Retry after the app has processed the screen transition. Only the
            // same request and focused app reach this branch.
            if check == 0 { applied = apply() }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { verify(check+1) }
        } else {
            let code = applied.resized == .success && applied.moved == .success ? "bounds_mismatch" : "layout_rejected"
            complete("partial", code, "App opened, but its window did not reach the requested layout.", actual:actual, expected:desired)
        }
    }
    DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { verify(0) }
}
