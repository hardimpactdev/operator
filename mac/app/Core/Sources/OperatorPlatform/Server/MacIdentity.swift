import Foundation
import IOKit
import OperatorCore
import SystemConfiguration

/// This Mac's hardware UUID and computer name, for the device key the platform knows it by
/// (Rust read them with `ioreg -rd1 -c IOPlatformExpertDevice` and `scutil --get ComputerName`).
public enum MacIdentity {
    /// `IOPlatformUUID` of the platform expert; nil when IOKit does not give it.
    public static func hardwareUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (value as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The name in System Settings → General → Sharing.
    public static func computerName() -> String? {
        SCDynamicStoreCopyComputerName(nil, nil) as String?
    }

    /// The key and name for sign-in.
    @Sendable public static func device() throws(ServerAccountError) -> DeviceIdentity {
        guard let uuid = hardwareUUID() else { throw ServerAccountError("Cannot read this Mac's identity") }
        return DeviceIdentity(hardwareUUID: uuid, computerName: computerName())
    }

    /// The real client: URLSession, the login Keychain and this Mac's identity.
    public static func client() -> ServerAccountClient {
        ServerAccountClient(transport: URLSessionServerTransport(), tokens: DeviceTokens(store: KeychainSecretStore()),
                            identity: { () throws(ServerAccountError) -> DeviceIdentity in try MacIdentity.device() })
    }
}
