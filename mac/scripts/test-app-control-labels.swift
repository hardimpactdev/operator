@main struct AppControlLabelTest {
    static func main() {
        precondition(canonicalAppControlLabel("Browser B") == "Browser")
        precondition(canonicalAppControlLabel("Browser") == "Browser")
        for label in ["Browser Back", "Open Browser B", "Browser Beta", "Browser B ", "Toggle right panel"] {
            precondition(canonicalAppControlLabel(label) == label)
        }
        print("App control label checks passed")
    }
}
