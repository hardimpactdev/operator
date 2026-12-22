import Foundation
import Testing
@testable import OperatorCore

struct ProductIdentityTests {
    @Test func operator_identities() {
        #expect(ProductIdentity.bundleID == "com.nckrtl.operator")
        #expect(DeviceTokens.service == "com.nckrtl.operator.server")
        #expect(ProductIdentity.dataURL(home: URL(fileURLWithPath: "/test-home")).path == "/test-home/Library/Application Support/com.nckrtl.operator")
        #expect(ProductIdentity.localAPIProductName == "Operator")
        #expect(ProductIdentity.localAPITokenHeader == "X-Operator-Token")
        #expect(ProductIdentity.modelBaseURL == "https://cdn.nckrtl.com/operator")
    }
}
