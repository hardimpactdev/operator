import Foundation

/// Operator's identities. The bundle setting is generated from bundleID by
/// scripts/sync-product-identity.py.
public enum ProductIdentity {
    public static let bundleID = "com.nckrtl.operator"
    public static let keychainService = "com.nckrtl.operator.server"
    public static let dataFolder = "com.nckrtl.operator"
    public static let localAPIProductName = "Operator"
    public static let localAPITokenHeader = "X-Operator-Token"
    /// Salts the hardware UUID for the platform's device key (a new salt makes every Mac a new device).
    public static let deviceSalt = "operator-device-v1:"

    public static let repositoryURL = "https://github.com/nckrtl/operator"
    /// Operator's model mirror on R2 (scripts/publish-models.sh, prefix "operator"); Hugging Face is the fallback.
    public static let modelBaseURL = "https://cdn.nckrtl.com/operator"

    public static func dataURL(home: URL) -> URL {
        home.appending(path: "Library/Application Support/\(dataFolder)", directoryHint: .isDirectory)
    }
}
