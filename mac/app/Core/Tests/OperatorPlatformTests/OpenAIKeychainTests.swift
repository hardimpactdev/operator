import Foundation
import Testing
@testable import OperatorPlatform

struct OpenAIKeychainTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OPERATOR_TEST_KEYCHAIN"] == "1"))
    func isolatedItem() async throws {
        let keys = OpenAIKeychain(testID: UUID())
        #expect(try await keys.readKey() == nil)
        do {
            try await keys.saveKey("temporary-fixture")
            #expect(try await keys.readKey() == "temporary-fixture")
            try await keys.saveKey("replacement-fixture")
            #expect(try await keys.readKey() == "replacement-fixture")
            try await keys.removeKey()
            #expect(try await keys.readKey() == nil)
        } catch {
            try? await keys.removeKey()
            throw error
        }
    }
}
