// Shared action context checks. Adapters supply identities; the executor need not
// know whether an identity represents a thread, document, tab, or folder.
enum ActionContextState: String { case same, changed, unavailable }
struct ActionContextCheck {
    let state: ActionContextState
    let dimension: String
    let detail: String
    var evidence: [String: String] { ["state": state.rawValue, "dimension": dimension, "detail": detail] }
}
func checkActionContext(dimension: String, label: String, expected: String?, observed: String?, complete: Bool = true) -> ActionContextCheck {
    guard complete, let expected, !expected.isEmpty, let observed, !observed.isEmpty else {
        return ActionContextCheck(state: .unavailable, dimension: dimension, detail: "Could not verify \(label).")
    }
    if expected != observed { return ActionContextCheck(state: .changed, dimension: dimension, detail: "The \(label) changed.") }
    return ActionContextCheck(state: .same, dimension: dimension, detail: "The \(label) is unchanged.")
}
