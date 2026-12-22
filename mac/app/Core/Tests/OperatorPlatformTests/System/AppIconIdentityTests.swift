import Testing
@testable import OperatorPlatform

@Suite("Annotator presentation identity")
struct AppIconIdentityTests {
    @Test func mainAndHelper() {
        #expect(AppIconIdentity.isAnnotator(id: "com.nckrtl.annotator"))
        #expect(AppIconIdentity.isAnnotator(id: "com.nckrtl.annotator.native"))
        #expect(AppIconIdentity.isAnnotator(id: "com.nckrtl.annotator.capture"))
    }
    @Test func oldNameOnlyRecords() {
        #expect(AppIconIdentity.isAnnotator(id: nil, name: "Annotator"))
        #expect(AppIconIdentity.isAnnotator(id: nil, name: "AnnotatorNative"))
        #expect(AppIconIdentity.isAnnotator(id: "legacy-id", name: "Annotator Native"))
    }
    @Test func unrelatedApps() {
        #expect(!AppIconIdentity.isAnnotator(id: "com.nckrtl.annotatorOther"))
        #expect(!AppIconIdentity.isAnnotator(id: nil, name: "Other Annotator"))
        #expect(!AppIconIdentity.isAnnotator(id: nil))
    }
}
