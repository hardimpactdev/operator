// T3 may include the visible keyboard hint in its accessible button name.
// Match only observed complete labels, never arbitrary substring matches.
func canonicalAppControlLabel(_ label: String) -> String {
    switch label {
    case "Browser B": return "Browser"
    default: return label
    }
}
