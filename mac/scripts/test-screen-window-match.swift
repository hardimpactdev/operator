import CoreGraphics

@main struct ScreenWindowMatchTest {
    static func main() {
        let frame = CGRect(x: 100, y: 50, width: 1200, height: 800)
        let other = CGRect(x: 1500, y: 50, width: 1200, height: 800)
        let windows = [ScreenWindowCandidate(title: "Page", frame: other), ScreenWindowCandidate(title: "Page", frame: frame)]
        precondition(ScreenWindowMatch.index(in: windows, title: "Page - Google Chrome - Nick", frame: frame) == 1)
        precondition(ScreenWindowMatch.index(in: windows, title: "Page", frame: nil) == nil)
        precondition(ScreenWindowMatch.index(in: windows, title: "Page", frame: CGRect(x: 400, y: 400, width: 300, height: 300)) == nil)
        precondition(ScreenWindowMatch.index(in: [windows[1], windows[1]], title: "Page", frame: frame) == nil)
        precondition(ScreenWindowMatch.index(in: [windows[1]], title: "Page", frame: nil) == 0)
        precondition(ScreenWindowMatch.index(in: [windows[1]], title: nil, frame: nil) == nil)
        print("Window matching passed: title differences, multiple windows, missing bounds, ambiguity, and unmatched geometry.")
    }
}
