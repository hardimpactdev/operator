import UIKit

/// Where the keyboard types: iOS's text proxy on the phone, a fake text field in the test app
/// (Harness/), so the keyboard's own code can be tested in the simulator.
@MainActor
protocol TextTarget: AnyObject {
    var documentContextBeforeInput: String? { get }
    var documentContextAfterInput: String? { get }
    var autocorrectionType: UITextAutocorrectionType { get }
    var autocapitalizationType: UITextAutocapitalizationType { get }
    var returnKeyType: UIReturnKeyType { get }
    var keyboardType: UIKeyboardType { get }
    var hasText: Bool { get }
    /// Which text this is: another value means another field or document.
    var documentIdentifier: UUID? { get }
    func insertText(_ text: String)
    func deleteBackward()
    func adjustTextPosition(byCharacterOffset offset: Int)
}

/// iOS's text proxy as a TextTarget.
final class ProxyTarget: TextTarget {
    private let proxy: UITextDocumentProxy
    init(_ proxy: UITextDocumentProxy) { self.proxy = proxy }

    var documentContextBeforeInput: String? { proxy.documentContextBeforeInput }
    var documentContextAfterInput: String? { proxy.documentContextAfterInput }
    var autocorrectionType: UITextAutocorrectionType { proxy.autocorrectionType ?? .default }
    var autocapitalizationType: UITextAutocapitalizationType { proxy.autocapitalizationType ?? .sentences }
    var returnKeyType: UIReturnKeyType { proxy.returnKeyType ?? .default }
    var keyboardType: UIKeyboardType { proxy.keyboardType ?? .default }
    var hasText: Bool { proxy.hasText }
    /// Read in Objective-C: Swift imports the proxy's identifier as a UUID that is never nil, but a
    /// field that has gone (the keyboard closing) answers nil, and Swift then stops the keyboard
    /// with a trap. The keyboard's process ended on every close, and iOS sometimes showed Apple's
    /// keyboard at the next open (2026-11-27).
    var documentIdentifier: UUID? { OperatorDocumentIdentifier(proxy).flatMap { UUID(uuidString: $0) } }
    func insertText(_ text: String) { proxy.insertText(text) }
    func deleteBackward() { proxy.deleteBackward() }
    func adjustTextPosition(byCharacterOffset offset: Int) { proxy.adjustTextPosition(byCharacterOffset: offset) }
}
