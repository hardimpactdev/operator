import Foundation

/// Presentation identity only. Never changes stored history or command targets.
public enum AppIconIdentity {
    public static func isAnnotator(id: String?, name: String? = nil) -> Bool {
        let id = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if id == "com.nckrtl.annotator" || id.hasPrefix("com.nckrtl.annotator.") { return true }
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name == "annotator" || name == "annotatornative" || name == "annotator native"
    }
}
