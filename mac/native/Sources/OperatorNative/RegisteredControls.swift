import AppKit
import ApplicationServices

// Ported from an earlier executor prototype (ScopedAX.swift). The planner supplies only
// semantic goals. Handles, identity, eligibility and verification stay native.
final class RegisteredControls {
    static let version = "registered-controls-v1"
    private let lock = NSLock()
    private var active: String?
    private var seen = Set<String>()
    private let queue = DispatchQueue(label: "product.registered-controls", qos: .userInitiated)
    private let phase: (String, String) -> Void
    private let emitResult: ([String: Any]) -> Void
    private let registry: [String: [String: [String]]]
    init(registry: [String: [String: [String]]], phase: @escaping (String,String) -> Void = {_,_ in}, emit: @escaping ([String: Any]) -> Void) {
        self.registry = registry; self.phase = phase; self.emitResult = emit
    }
    func cancel(_ id: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let id { seen.insert(id); if active == id { active = nil } } else { active = nil }
    }
    private func owns(_ id: String) -> Bool { lock.lock(); defer {lock.unlock()}; return active == id }
    func run(id: String, appID: String, skill: String, desired: String, trial: Bool) {
        lock.lock()
        if seen.contains(id) { lock.unlock(); return }
        seen.insert(id); active = id
        if seen.count > 1000 { seen = [id] }
        lock.unlock()
        queue.async {
            guard self.owns(id) else { return }
            guard trial, self.registry[appID]?[skill]?.contains(desired) == true else {
                self.finish(id, "failed", "unsupported_skill", "The requested app control is not enabled or registered."); return
            }
            do {
                let session = try ControlSession(appID: appID, skill: skill, desired: desired)
                self.check(session, id: id, dispatched: false, started: Date(), initial: nil)
            } catch { self.finish(id,"failed","context_unavailable",error.localizedDescription) }
        }
    }
    private func finish(_ id: String, _ status: String, _ code: String, _ message: String, evidence: [String: Any] = [:], skipped: Bool = false) {
        lock.lock(); guard active == id else {lock.unlock();return}; active = nil; lock.unlock()
        var result: [String: Any] = ["requestId":id,"status":status,"code":code,"message":message,"skipped":skipped,"adapterVersion":Self.version]
        result.merge(evidence) { _,new in new }; emitResult(result)
    }
    private func check(_ session: ControlSession, id: String, dispatched: Bool, started: Date, initial: [String: Any]?) {
        guard owns(id) else {return}
        do {
            try session.validate(allowGeometryChange:dispatched)
            phase(id, dispatched ? "verifying" : "grounding")
            let snapshot = try session.snapshot { !self.owns(id) }
            guard owns(id) else {return}
            try session.validate(allowGeometryChange:dispatched)
            let choice = try session.decide(snapshot)
            let evidence: [String: Any] = ["appVersion":session.appVersion,"initialState":initial ?? snapshot.evidence,"verifiedState":snapshot.evidence,"dispatchAttempted":dispatched]
            if choice == nil {
                finish(id,"success","verified",dispatched ? "Requested control state verified." : "Requested control state is already set.",evidence:evidence,skipped:!dispatched); return
            }
            if dispatched {
                guard Date().timeIntervalSince(started) < 4 else { finish(id,"failed","postcondition_unverified","The app did not confirm the requested state.",evidence:evidence); return }
                queue.asyncAfter(deadline:.now()+0.1) { self.check(session,id:id,dispatched:true,started:started,initial:initial) }
                return
            }
            // Re-read and bind before dispatch; never use a planner/old snapshot handle.
            let fresh = try session.snapshot { !self.owns(id) }
            try session.validate()
            guard owns(id) else {return}
            guard let target = try session.decide(fresh) else {
                finish(id,"success","already_satisfied","Requested control state is already set.",evidence:["initialState":fresh.evidence,"dispatchAttempted":false],skipped:true); return
            }
            guard let previous = choice, previous.signature == target.signature else { throw ControlError("Control changed before dispatch.") }
            guard target.enabled, target.actions.contains(kAXPressAction), target.visible else { throw ControlError("Control is not actionable.") }
            // One dispatch only. A timeout or failed acknowledgement still needs
            // independent readback, never an automatic second click.
            guard owns(id) else {return}
            lock.lock()
            guard active == id else {lock.unlock();return}
            _ = AXUIElementPerformAction(target.element,kAXPressAction as CFString)
            lock.unlock()
            phase(id,"dispatched")
            queue.asyncAfter(deadline:.now()+0.1) { self.check(session,id:id,dispatched:true,started:Date(),initial:snapshot.evidence) }
        } catch {
            guard owns(id) else {return}
            finish(id,"failed","control_unverified",error.localizedDescription,evidence:["dispatchAttempted":dispatched,"initialState":initial ?? [:]])
        }
    }
}
private struct ControlError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? {message}
}
private func controlAttr(_ node: AXUIElement,_ name: String) -> CFTypeRef? {
    var value: CFTypeRef?; return AXUIElementCopyAttributeValue(node,name as CFString,&value) == .success ? value : nil
}
private func controlRect(_ node: AXUIElement) -> CGRect? {
    guard let p = controlAttr(node,kAXPositionAttribute), CFGetTypeID(p)==AXValueGetTypeID(),
          let s = controlAttr(node,kAXSizeAttribute), CFGetTypeID(s)==AXValueGetTypeID() else {return nil}
    var point = CGPoint.zero; var size = CGSize.zero
    guard AXValueGetValue(unsafeBitCast(p,to:AXValue.self),.cgPoint,&point), AXValueGetValue(unsafeBitCast(s,to:AXValue.self),.cgSize,&size) else {return nil}
    return CGRect(origin:point,size:size)
}
private struct NativeControl {
    let element: AXUIElement
    let label: String
    let role: String
    let enabled: Bool
    let visible: Bool
    let selected: Bool?
    let rect: CGRect
    let actions: [String]
    var signature: String { "\(label)|\(role)|\(enabled)|\(visible)|\(String(describing:selected))|\(rect)|\(actions.sorted())" }
    var evidence: [String: Any] { ["label":label,"role":role,"enabled":enabled,"visible":visible,"selected":selected as Any? ?? NSNull()] }
}
private struct ControlSnapshot {
    let rows: [NativeControl]
    let visited: Int
    var evidence: [String: Any] { ["controls":rows.map(\.evidence),"visited":visited,"scope":"bounded window excluding private inputs, tables and outlines"] }
}
private final class ControlSession {
    let appID: String, skill: String, desired: String, appVersion: String
    let pid: pid_t
    let application: AXUIElement, window: AXUIElement
    let bounds: CGRect
    init(appID: String, skill: String, desired: String) throws {
        guard AXIsProcessTrusted() else {throw ControlError("Accessibility permission is unavailable.")}
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier:appID)
        guard apps.count == 1, let app = apps.first, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {throw ControlError("The target app must be frontmost and unambiguous.")}
        self.appID=appID; self.skill=skill; self.desired=desired; self.pid=app.processIdentifier
        appVersion=app.bundleURL.flatMap{Bundle(url:$0)?.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String} ?? "unknown"
        application=AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(application,0.05)
        guard let focused=controlAttr(application,kAXFocusedWindowAttribute),CFGetTypeID(focused)==AXUIElementGetTypeID() else {throw ControlError("The target has no accessible focused window.")}
        let win=unsafeBitCast(focused,to:AXUIElement.self)
        guard let rect=controlRect(win) else {throw ControlError("Focused-window geometry is unavailable.")}
        window=win; bounds=rect
        try validate()
    }
    func validate(allowGeometryChange: Bool = false) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else {throw ControlError("Focused application changed. Routine stopped.")}
        guard let focused=controlAttr(application,kAXFocusedWindowAttribute),CFGetTypeID(focused)==AXUIElementGetTypeID(),CFEqual(focused,window),
              (allowGeometryChange || controlRect(window)==bounds) else {throw ControlError("Focused window or layout changed. Routine stopped.")}
        guard (controlAttr(window,kAXModalAttribute) as? Bool) != true,
              (controlAttr(window,"AXSheets") as? [AXUIElement] ?? []).isEmpty else {throw ControlError("A modal dialog blocks this control.")}
    }
    func snapshot(cancelled: () -> Bool) throws -> ControlSnapshot {
        var queue: [(AXUIElement,Int)] = [(window,0)], index=0, rows:[NativeControl]=[]
        guard let visibleBounds=controlRect(window) else {throw ControlError("Window geometry unavailable.")}
        let deadline=Date().addingTimeInterval(1)
        let labels=skill == "sidebar" ? ["Show Sidebar","Hide Sidebar"] : [desired]
        while index<queue.count {
            if cancelled() {throw ControlError("Cancelled")}
            guard index<1200,Date()<deadline else {throw ControlError("The control scan was incomplete.")}
            let (node,depth)=queue[index]; index+=1
            let role=controlAttr(node,kAXRoleAttribute) as? String ?? ""
            if role.contains("Secure") || [kAXTextFieldRole,kAXTextAreaRole,kAXComboBoxRole,kAXTableRole,kAXOutlineRole,kAXMenuBarRole].contains(role) {continue}
            if role == kAXSheetRole || role == "AXDialog" {throw ControlError("A dialog blocks this control.")}
            let names=[kAXTitleAttribute,kAXDescriptionAttribute,"AXHelp"].compactMap {controlAttr(node,$0) as? String}
            if let label=names.first(where:{labels.contains($0)}), [kAXRadioButtonRole,kAXButtonRole].contains(role),let rect=controlRect(node) {
                var actionNames:CFArray?; AXUIElementCopyActionNames(node,&actionNames)
                var selected:Bool?
                if let value=controlAttr(node,kAXValueAttribute) as? NSNumber, [0,1].contains(value.intValue) {selected=value.boolValue}
                else {selected=controlAttr(node,kAXSelectedAttribute) as? Bool}
                rows.append(NativeControl(element:node,label:label,role:role,enabled:controlAttr(node,kAXEnabledAttribute) as? Bool == true,visible:rect.width>1 && rect.height>1 && visibleBounds.intersects(rect),selected:selected,rect:rect,actions:actionNames as? [String] ?? []))
            }
            let children=controlAttr(node,kAXChildrenAttribute) as? [AXUIElement] ?? []
            if depth>=30 && !children.isEmpty {throw ControlError("The control scan reached its depth limit.")}
            queue += children.map{($0,depth+1)}
        }
        return ControlSnapshot(rows:rows,visited:index)
    }
    func decide(_ snapshot:ControlSnapshot) throws -> NativeControl? {
        let rows=snapshot.rows.filter(\.visible)
        if skill == "select_tab" {
            let targets=rows.filter{$0.label==desired && $0.role==kAXRadioButtonRole}
            guard targets.count==1,let target=targets.first,let selected=target.selected else {throw ControlError("The requested tab or its selected state is missing or ambiguous.")}
            return selected ? nil : target
        }
        let done=desired == "visible" ? "Hide Sidebar" : "Show Sidebar"
        let targets=rows.filter{$0.role==kAXButtonRole}
        guard targets.count==1,let target=targets.first else {throw ControlError("Sidebar state is missing or ambiguous.")}
        return target.label==done ? nil : target
    }
}
