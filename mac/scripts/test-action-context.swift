@main struct ActionContextTests {
    static func main() {
        for label in ["selected thread", "active document", "selected tab", "folder"] {
            precondition(checkActionContext(dimension: "content", label: label, expected: "A", observed: "A").state == .same)
            precondition(checkActionContext(dimension: "content", label: label, expected: "A", observed: "B").state == .changed)
            precondition(checkActionContext(dimension: "content", label: label, expected: "A", observed: "B", complete: false).state == .unavailable)
            precondition(checkActionContext(dimension: "content", label: label, expected: "A", observed: nil).state == .unavailable)
        }
        precondition(checkActionContext(dimension: "window", label: "window", expected: "A", observed: "").state == .unavailable)
        print("Action context checks passed: same, changed, unavailable; incomplete evidence never proves change.")
    }
}
