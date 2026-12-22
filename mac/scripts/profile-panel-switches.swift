// Run while xctrace records the signed Operator on this Mac. Uses real clicks, not AXPress.
// OPERATOR_REVIEW_APP selects a separate signed candidate; defaults to the installed app.
// OPERATOR_REVIEW_PID targets an isolated demo process.
// This script changes no preferences or application data. Dispatch times are NOT frame times.
// For acceptance, inspect the trace, verify all 24 selections, and exclude panel-open frames.
import AppKit
import ApplicationServices
let environment = ProcessInfo.processInfo.environment
let targetPID = environment["OPERATOR_REVIEW_PID"].flatMap(Int32.init)
let targetPath = environment["OPERATOR_REVIEW_APP"] ?? NSHomeDirectory()+"/Applications/Operator.app"
guard let app = NSWorkspace.shared.runningApplications.first(where: {
    if let targetPID { return $0.processIdentifier == targetPID }
    return $0.bundleURL?.path == targetPath
}) else { fputs("Operator not running\n", stderr); exit(1) }
guard AXIsProcessTrusted() else {
    fputs("The profiling driver requires Accessibility access\n", stderr)
    exit(2)
}
let ax = AXUIElementCreateApplication(app.processIdentifier)
func attr(_ el: AXUIElement, _ key: String) -> CFTypeRef? { var out: CFTypeRef?; AXUIElementCopyAttributeValue(el,key as CFString,&out); return out }
func find(_ el: AXUIElement, _ match: (AXUIElement)->Bool) -> AXUIElement? {
 if match(el) { return el }
 for c in attr(el,kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let r = find(c,match) { return r } }
 return nil
}


let panelVisible = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String:Any]] ?? []).contains {
    $0[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier && $0[kCGWindowName as String] as? String == "Operator transcriptions"
}
if !panelVisible, let item = find(ax, { attr($0,kAXRoleAttribute) as? String == kAXMenuBarItemRole && attr($0,kAXDescriptionAttribute) as? String == "Operator" }) {
    AXUIElementPerformAction(item,kAXPressAction as CFString)
    Thread.sleep(forTimeInterval: 0.5)
}
let commandsSelected = find(ax, { attr($0, kAXDescriptionAttribute) as? String == "Commands" && attr($0, kAXRoleAttribute) as? String == "AXRadioButton" })
    .flatMap { attr($0, kAXValueAttribute) as? Int } == 1
let titles = commandsSelected ? ["Transcriptions", "Commands"] : ["Commands", "Transcriptions"]
for index in 0..<24 {
    let title = titles[index % 2]
    guard let tab = find(ax, { attr($0, kAXDescriptionAttribute) as? String == title && attr($0, kAXRoleAttribute) as? String == "AXRadioButton" }) else {
        print("Panel/tab unavailable; aborting"); exit(1)
    }
    let before = attr(tab, kAXValueAttribute) as? Int ?? -1
    let start = ProcessInfo.processInfo.systemUptime
    var point = CGPoint.zero
    var size = CGSize.zero
    guard let positionValue = attr(tab, kAXPositionAttribute), let sizeValue = attr(tab, kAXSizeAttribute) else { exit(2) }
    AXValueGetValue(positionValue as! AXValue, .cgPoint, &point)
    AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
    point.x += size.width / 2; point.y += size.height / 2
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    let result = AXError.success
    print(String(format: "switch=%d uptime=%.6f input_dispatch_ms=%.3f result=%d", index, start, (ProcessInfo.processInfo.systemUptime-start)*1000, result.rawValue))
    Thread.sleep(forTimeInterval: 0.6)
    let after = find(ax, { attr($0, kAXDescriptionAttribute) as? String == title && attr($0, kAXRoleAttribute) as? String == "AXRadioButton" }).flatMap { attr($0, kAXValueAttribute) as? Int } ?? -1
    print("selected", title, "before", before, "after", after)
    guard before == 0, after == 1 else {
        fputs("Selection did not change as expected; trace is not a valid 24-switch run\n", stderr)
        exit(3)
    }
}
