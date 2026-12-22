import Foundation
import OperatorCore

/// Fixed executor contracts, not conditions supplied by a language model (port of
/// `src/routines/contracts.ts` and `request.ts`).
public enum Contracts {
    public static let version = "operator-native-contracts-v2"

    public enum Dimension: String, Sendable, Codable, Hashable { case application, window, content }

    /// What must stay the same while a step runs.
    public static func requiredContext(_ action: StepAction) -> [Dimension] {
        switch action {
        case .switchRoom, .openLink, .openURL: []
        case .ensureControl: [.application, .window, .content]
        case .ensureSkill, .positionWindow, .closeWindow: [.application, .window]
        default: [.application]
        }
    }

    public static func contract(_ action: StepAction) -> ActionContract {
        let common = ["Target is a resolved installed app other than Operator", "Request has not been cancelled"]
        let context = requiredContext(action)
        switch action {
        case .activateApp:
            return ActionContract(context: context, version: version, preconditions: common, postconditions: ["Target process is running and frontmost"])
        case .positionWindow:
            return ActionContract(context: context, version: version,
                                  preconditions: common + ["Requested display remains connected", "Accessibility permission is available", "Target app and focused window remain unchanged during verification"],
                                  postconditions: ["Target app is frontmost", "Window is on the requested display", "Window bounds match the requested work-area layout within six points"])
        case .ensureSkill:
            return ActionContract(context: context, version: Skills.version,
                                  preconditions: common + ["Explicit control trial enabled", "Registered app, skill and desired state", "Focused window identified, no modal dialog", "Unique visible enabled AXPress control from a fresh bounded scan"],
                                  postconditions: ["A separate fresh read positively confirms the requested selected tab or sidebar state"])
        case .ensureControl:
            return ActionContract(context: context, version: version,
                                  preconditions: common + ["T3 Code named-control adapter is supported", "Accessibility permission is available", "Required application, window and content context remains unchanged", "Required controls are uniquely identified and enabled"],
                                  postconditions: ["Integrated browser address field is visible, or terminal toggle state is on, as requested"])
        case .closeWindow:
            return ActionContract(context: context, version: version,
                                  preconditions: common + ["At most one target process exists", "Accessibility permission is available", "Focused or main window has an accessible close button"],
                                  postconditions: ["Original target window is absent from its app window list, or target process has terminated"])
        case .quitApp:
            return ActionContract(context: context, version: version,
                                  preconditions: common + ["At most one target process exists", "Use graceful termination only; do not escalate or dismiss save dialogs"],
                                  postconditions: ["Target process has terminated or was already stopped"])
        case .switchRoom:
            return ActionContract(context: context, version: version,
                                  preconditions: ["Rooms is installed (~/.local/bin/rooms)", "Room words are passed to Rooms unchanged; Rooms owns the lookup", "Request has not been cancelled"],
                                  postconditions: ["Rooms reports the room entered with every window in place and its app state shown (status completed)"])
        case .openLink:
            return ActionContract(context: context, version: version,
                                  preconditions: ["The URL is one of your custom triggers, exactly as entered", "The scheme is not file, javascript, data, about, blob or vbscript", "A registered app handles the URL", "Request has not been cancelled"],
                                  postconditions: ["The app that handles the URL is running and frontmost (whether it acted on the URL is not verified)"])
        case .openURL:
            return ActionContract(context: context, version: version,
                                  preconditions: ["The address is the only web address in the spoken request, said in full", "It is an http or https address with a dotted host and no user name or password", "A named browser is installed", "Request has not been cancelled"],
                                  postconditions: ["The browser is running and frontmost (whether the page loaded is not verified)"])
        case .killApp:
            return ActionContract(context: context, version: version,
                                  preconditions: common + ["At most one target process exists", "Explicit force-quit operation is requested"],
                                  postconditions: ["Target process has terminated or was already stopped"])
        }
    }

    private static let nonAction = [
        JSRegex(#"^(?:please\s+)?(?:tell me (?:how|about)|explain|describe|what (?:does|would|is)|how (?:do|does|would|can|to)|write|type|quote|do not|don't|never)\b"#),
        JSRegex(#"^(?:yesterday|last (?:night|week)|if (?:i|we)|(?:i|we|he|she|they|my colleague|someone) (?:usually|always|used to|opened|said|explained|would))\b"#),
        JSRegex(#"["“”]"#),
    ]

    /// Narration, information or quoted text: never an action (`nonActionRequest`). These gates
    /// identify non-action speech; they do not list supported commands.
    public static func nonActionRequest(_ text: String) -> Bool {
        let value = text.jsTrimmed.lowercased()
        return nonAction.contains { $0.test(value) }
    }
}

/// A step's fixed contract, recorded with each step.
public struct ActionContract: Sendable, Hashable, Codable {
    public var context: [Contracts.Dimension]
    public var version: String
    public var preconditions: [String]
    public var postconditions: [String]
}
