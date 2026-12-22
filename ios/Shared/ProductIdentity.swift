import Foundation

/// Installed identities. Generated project values come from this file.
enum ProductIdentity {
    static let appBundleID = "com.nckrtl.operator.ios"
    static let keyboardBundleID = "com.nckrtl.operator.ios.keyboard"
    static let recordingBundleID = "com.nckrtl.operator.ios.recording"
    static let harnessBundleID = "com.nckrtl.operator.ios.harness"
    static let harnessTestsBundleID = "com.nckrtl.operator.ios.harness.uitests"
    static let deviceTestsBundleID = "com.nckrtl.operator.ios.deviceuitests"
    static let appGroup = "group.com.nckrtl.operator"
    /// Darwin notifications between the app and its extensions.
    static let signalPrefix = "com.nckrtl.operator."
    static let urlSchemes = ["operator"]
}
