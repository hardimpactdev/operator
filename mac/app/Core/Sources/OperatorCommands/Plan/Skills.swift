import Foundation

/// The App controls trial's registry (port of `src/routines/skills.ts` and `skills.json`), and the
/// two features that stay off.
public enum Skills {
    /// Settings → Commands no longer offers the online planner or the App controls trial (/// 2026-10-03, "for now"): both stay off, whatever an older build stored in
    /// `routinePlanner` and `controlTrial`. Their code stays for a later return.
    public static let onlinePlanner = false
    public static let controlTrial = false

    /// `skills.json`'s version.
    public static let version = "registered-controls-v1"
    /// `skills.json`'s apps: bundle ID → skill → the desired states it may ensure.
    public static let registry: [String: [Skill: [String]]] = [
        "com.apple.clock": [.selectTab: ["World Clock", "Alarms", "Stopwatch", "Timers"]],
        "com.apple.Dictionary": [.selectTab: ["All", "English", "English Thesaurus", "Dutch", "Dutch - English", "Wikipedia"]],
        "com.apple.ActivityMonitor": [.selectTab: ["CPU", "Memory", "Energy", "Disk", "Network"]],
        "com.apple.calculator": [.sidebar: ["visible", "hidden"]],
    ]

    public static func supports(appId: String, skill: Skill, desired: String) -> Bool {
        registry[appId]?[skill]?.contains(desired) == true
    }

    /// The apps that offer this state.
    public static func apps(skill: Skill, desired: String) -> [String] {
        registry.keys.sorted().filter { supports(appId: $0, skill: skill, desired: desired) }
    }

    /// Every inventory passes through here: the trial flag and your triggers.
    public static func withTrial(_ inventory: Inventory, triggers: [CustomTrigger]) -> Inventory {
        var result = applyCustomTriggers(inventory, triggers)
        result.controlTrial = controlTrial
        return result
    }

    private static let sidebarPattern = JSRegex("^(show|hide) (?:the |its )?sidebar$")
    private static let selectPattern = JSRegex("^(select|click|show|switch to|go to) (?:the )?(.+?)(?: tab)?$")
    private static let trailingPunctuation = JSRegex("[.!?]+$")

    /// Semantic state names come from the registry, never cached Accessibility handles.
    public static func requested(_ text: String) -> (skill: Skill, desired: String)? {
        let phrase = trailingPunctuation.replace(text.jsTrimmed, with: "", global: false).lowercased()
        if let sidebar = sidebarPattern.exec(phrase) {
            return (.sidebar, ["hide", "close"].contains(sidebar[1] ?? "") ? "hidden" : "visible")
        }
        guard let match = selectPattern.exec(phrase), let wanted = match[2] else { return nil }
        let labels = registry.keys.sorted().flatMap { registry[$0]?[.selectTab] ?? [] }.uniqued()
        return labels.first { $0.lowercased() == wanted }.map { (.selectTab, $0) }
    }

    private static let controlPattern = JSRegex(#"^(?:please\s+)?(?:select|click|switch to)\b|^(?:show|hide) (?:the |its )?sidebar[.!?]*$"#, ignoreCase: true)

    /// Routing hints, not authorization to click a predicted control.
    public static func isControlRequest(_ text: String) -> Bool { controlPattern.test(text.jsTrimmed) }
}
