import AppKit
import ApplicationServices

@main struct FrontmostPIDChecks {
    static func main() {
        // The VM failure: LaunchServices has TextEdit but its processIdentifier is -1.
        // AX's application object carries the real process ID independently of LaunchServices.
        let application = AXUIElementCreateApplication(getpid())
        var actual: pid_t = 0
        precondition(AXUIElementGetPid(application, &actual) == .success)
        precondition(actual == getpid())
        for missing: pid_t? in [nil, -1, 0] {
            precondition(FrontmostPID.resolve(workspacePID: missing) { actual } == actual)
            precondition(FrontmostPID.resolve(workspacePID: missing) { nil } == nil)
            precondition(FrontmostPID.resolve(workspacePID: missing) { -1 } == nil)
            precondition(FrontmostPID.resolve(workspacePID: missing) { 0 } == nil)
        }
        // A valid workspace PID works without asking for AX permission.
        precondition(FrontmostPID.resolve(workspacePID: actual) { fatalError("Unneeded AX query") } == actual)
        // Focus moving or becoming unreadable cannot pass a previously captured target's guard.
        let target = FrontmostPID.resolve(workspacePID: -1) { actual }
        precondition(FrontmostPID.resolve(workspacePID: -1) { actual + 1 } != target)
        precondition(FrontmostPID.resolve(workspacePID: -1) { nil } != target)
        print("Frontmost PID: invalid workspace PID recovery and focus guards passed")
    }
}
