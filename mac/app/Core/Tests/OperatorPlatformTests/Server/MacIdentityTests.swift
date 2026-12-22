import Foundation
import Testing
import OperatorCore
@testable import OperatorPlatform

/// server_account.rs `device_key_is_stable_and_hashed` on this Mac. No Keychain access.
@Suite("This Mac's identity for the Operator server")
struct MacIdentityTests {
    @Test func the_device_key_is_stable_and_hashed() throws {
        let first = try MacIdentity.device()
        #expect(first == (try MacIdentity.device()))
        #expect(first.key.count == 64 && first.key.allSatisfy(\.isHexDigit))
        #expect(!first.key.contains("-"), "the raw UUID never leaves the Mac")
        let uuid = try #require(MacIdentity.hardwareUUID())
        #expect(!first.key.contains(uuid.lowercased()))
        // The same UUID as ioreg shows, so a Mac signed in from the Tauri app keeps its device.
        let ioreg = Process()
        ioreg.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
        ioreg.arguments = ["-rd1", "-c", "IOPlatformExpertDevice"]
        let pipe = Pipe()
        ioreg.standardOutput = pipe
        try ioreg.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ioreg.waitUntilExit()
        let line = try #require(text.split(separator: "\n").first { $0.contains("\"IOPlatformUUID\"") })
        #expect(line.split(separator: "\"").dropFirst(3).first.map(String.init) == uuid)
        #expect(!first.name.isEmpty)
    }

    @Test func an_address_that_does_not_answer_is_an_error() async {
        // An address nothing listens on: no answer is an error, never a made-up response.
        let transport = URLSessionServerTransport(timeout: 2)
        await #expect(throws: (any Error).self) {
            try await transport.send(ServerRequest(.get, URL(string: "http://127.0.0.1:9/")!))
        }
    }
}
