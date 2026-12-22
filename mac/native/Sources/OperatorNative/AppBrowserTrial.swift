import AppKit
import ApplicationServices

// Narrow named-control adapter shared by Settings trial and typed routines. No model-selected control is executed.
private func trialValue(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
    return value
}
private func trialElement(_ node: AXUIElement, _ name: String) -> AXUIElement? {
    guard let value = trialValue(node, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}
private func trialURL(_ node: AXUIElement) -> String? {
    if let url = trialValue(node, "AXURL") as? URL { return url.absoluteString }
    return trialValue(node, "AXURL") as? String
}
private struct TrialSnapshot {
    var route = ""
    var controls: [String: [AXUIElement]] = [:]
    var panelOpen: Bool?
    var terminalOpen: Bool?
    var complete = false
    func unique(_ label: String) -> AXUIElement? {
        guard let nodes = controls[label], nodes.count == 1 else { return nil }
        return nodes[0]
    }
}
private func trialSnapshot(_ window: AXUIElement) -> TrialSnapshot {
    var result = TrialSnapshot()
    var queue = [window]
    var count = 0
    let deadline = Date().addingTimeInterval(1)
    while let node = queue.popLast() {
        count += 1
        if count > 2200 || Date() > deadline { return result }
        let role = trialValue(node, kAXRoleAttribute) as? String ?? ""
        if role == "AXWebArea" {
            guard let url = trialURL(node), (url.hasPrefix("conn://app/") || url.hasPrefix("t3code://app/")) else { continue }
            if !result.route.isEmpty && result.route != url { return result }
            result.route = url
        }
        if ["AXButton", "AXCheckBox", "AXTextField", "AXRadioButton"].contains(role) {
            let labels = [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"].compactMap { trialValue(node, $0) as? String }.map(canonicalAppControlLabel)
            for label in ["Toggle right panel", "Toggle terminal drawer", "Browser", "Search or enter URL", "Add panel surface"] where labels.contains(label) {
                if trialValue(node, kAXEnabledAttribute) as? Bool != false {
                    result.controls[label, default: []].append(node)
                    if label == "Toggle right panel", let value = trialValue(node, kAXValueAttribute) as? NSNumber { result.panelOpen = value.boolValue }
                    if label == "Toggle terminal drawer", let value = trialValue(node, kAXValueAttribute) as? NSNumber { result.terminalOpen = value.boolValue }
                }
            }
        }
        // Never read the conversation, secure fields or browser-page contents.
        if !["AXTextArea", "AXTextField", "AXComboBox", "AXStaticText"].contains(role),
           let children = trialValue(node, kAXChildrenAttribute) as? [AXUIElement] { queue.append(contentsOf: children.reversed()) }
    }
    result.complete = true
    return result
}

/// Shows T3's integrated browser or terminal drawer in the selected thread (`ensureAppControl`).
func runAppBrowserTrial(requestID: String, control requestedControl: String) {
    guard !wantsRecording, recorder == nil else {
        emit("navigationPositioned", ["requestId":requestID,"status":"failed","code":"recording_active","message":"Finish recording before testing app controls."]); return
    }
    navigationPlacementID = requestID
    var evidence: [String: Any] = [:]
    var clicks = 0
    var pressed = Set<String>()
    func finish(_ status: String, _ code: String, _ message: String) {
        guard navigationPlacementID == requestID else { return }
        navigationPlacementID = nil
        var fields: [String: Any] = ["requestId":requestID,"status":status,"code":code,"message":message,"skipped":status == "success" && clicks == 0]
        fields.merge(evidence) { _, new in new }
        emit("navigationPositioned", fields)
    }
    guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
          ["com.nckrtl.conn", "com.t3tools.t3code"].contains(app.bundleIdentifier ?? "") else { finish("failed","wrong_app","Conn (or T3 Code) must be focused and Accessibility must be available."); return }
    let pid = app.processIdentifier
    let application = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(application, 0.05)
    guard let window = trialElement(application, kAXFocusedWindowAttribute) else { finish("failed","no_window","No focused T3 window."); return }
    let initial = trialSnapshot(window)
    guard initial.complete, initial.route.contains("/#/"), initial.route.components(separatedBy: "/#/" ).last?.split(separator: "/").count == 2 else { finish("failed","context_unavailable","Could not identify the selected T3 thread."); return }
    let route = initial.route
    let version = app.bundleURL.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String } ?? "unknown"
    evidence = ["appVersion":version,"adapterVersion":"t3-controls-v3","initialState":["panelOpen":initial.panelOpen as Any? ?? NSNull(),"terminalOpen":initial.terminalOpen as Any? ?? NSNull(),"browserVisible":initial.unique("Search or enter URL") != nil]]
    func stopForContext(_ check: ActionContextCheck) {
        evidence["contextCheck"] = check.evidence
        finish("failed", "context_" + check.state.rawValue, check.detail + " Routine stopped.")
    }
    func valid() -> Bool {
        guard navigationPlacementID == requestID else { return false }
        guard !wantsRecording else { finish("failed", "recording_active", "A new recording started."); return false }
        let appCheck = checkActionContext(dimension: "application", label: "focused app", expected: String(pid), observed: NSWorkspace.shared.frontmostApplication.map { String($0.processIdentifier) })
        guard appCheck.state == .same else { stopForContext(appCheck); return false }
        let current = trialElement(application, kAXFocusedWindowAttribute)
        let windowCheck = checkActionContext(dimension: "window", label: "focused window", expected: "original", observed: current.map { CFEqual($0, window) ? "original" : "other" })
        guard windowCheck.state == .same else { stopForContext(windowCheck); return false }
        return true
    }
    var unavailableChecks = 0
    func step(_ attempt: Int) {
        guard valid() else { return }
        let snapshot = trialSnapshot(window)
        let context = checkActionContext(dimension: "content", label: "selected thread", expected: route, observed: snapshot.route, complete: snapshot.complete)
        if context.state == .unavailable && unavailableChecks < 2 {
            unavailableChecks += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { step(attempt) }
            return
        }
        guard context.state == .same else { stopForContext(context); return }
        unavailableChecks = 0
        evidence["contextCheck"] = context.evidence
        if requestedControl == "terminal" {
            if snapshot.terminalOpen == true { finish("success", "terminal_visible", "Terminal drawer is visible; toggle state verified."); return }
            guard snapshot.terminalOpen == false, let toggle = snapshot.unique("Toggle terminal drawer") else {
                finish("failed", "terminal_state_unknown", "No unambiguous terminal toggle state is available."); return
            }
            guard attempt < 12 else { finish("failed", "terminal_unverified", "Terminal drawer did not become visible."); return }
            if clicks == 0 {
                guard valid(), AXUIElementPerformAction(toggle, kAXPressAction as CFString) == .success else { finish("failed", "terminal_press_failed", "Could not open the terminal drawer."); return }
                clicks += 1
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { step(attempt + 1) }
            return
        }
        if snapshot.unique("Search or enter URL") != nil {
            finish("success","browser_visible","Integrated browser is open in the selected thread. Verified using Accessibility."); return
        }
        guard clicks < 3, attempt < 12 else { finish("failed","controls_unavailable","Could not expose the integrated browser with the available named controls."); return }
        let label = snapshot.panelOpen == false ? "Toggle right panel" : snapshot.panelOpen == true ? "Browser" : ""
        // Press each semantic control at most once; wait for state to change.
        if pressed.contains(label) { DispatchQueue.main.asyncAfter(deadline:.now()+0.2) { step(attempt+1) }; return }
        guard let control = snapshot.unique(label), valid(), AXUIElementPerformAction(control,kAXPressAction as CFString) == .success else {
            finish("failed","controls_unavailable","No unambiguous browser control is available. No blind toggle was sent."); return
        }
        clicks += 1
        pressed.insert(label)
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3) { step(attempt+1) }
    }
    step(0)
}
