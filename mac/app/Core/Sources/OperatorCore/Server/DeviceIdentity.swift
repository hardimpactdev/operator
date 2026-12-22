import CryptoKit
import Foundation

/// How this Mac names itself to the platform when it signs in (`server_account.rs` `device_key`,
/// `device_name`). The key is a salted SHA-256 of the hardware UUID, so signing in again on this
/// Mac brings its device record (and usage) back; the UUID itself never leaves the Mac.
public struct DeviceIdentity: Sendable, Equatable {
    /// Operator's salt (ProductIdentity.deviceSalt): a new salt makes every Mac a new device on the platform.
    public static let salt = ProductIdentity.deviceSalt

    /// 64 lowercase hex digits.
    public var key: String
    /// The computer's name, or "Mac".
    public var name: String

    public init(key: String, name: String) { self.key = key; self.name = name }

    /// From the hardware UUID as IOKit gives it (`IOPlatformUUID`) and the computer's name.
    public init(hardwareUUID: String, computerName: String?) {
        self.init(key: Self.key(hardwareUUID: hardwareUUID), name: Self.name(computerName))
    }

    public static func key(hardwareUUID: String, salt: String = DeviceIdentity.salt) -> String {
        SHA256.hash(data: Data((salt + hardwareUUID).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func name(_ computerName: String?) -> String {
        let trimmed = computerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Mac" : trimmed
    }
}
