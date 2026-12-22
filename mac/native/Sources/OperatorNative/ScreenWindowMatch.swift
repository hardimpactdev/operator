import CoreGraphics

// AX and ScreenCaptureKit titles can differ (for example Chrome profile suffixes).
// Match the focused window's geometry first; never guess among ambiguous windows.
struct ScreenWindowCandidate {
    let title: String?
    let frame: CGRect
}

enum ScreenWindowMatch {
    static func index(in candidates: [ScreenWindowCandidate], title: String?, frame: CGRect?) -> Int? {
        if let frame, frame.width > 0, frame.height > 0 {
            let matches = candidates.indices.filter { index in
                let other = candidates[index].frame
                return abs(other.minX - frame.minX) <= 4 && abs(other.minY - frame.minY) <= 4
                    && abs(other.width - frame.width) <= 4 && abs(other.height - frame.height) <= 4
            }
            if matches.count == 1 { return matches[0] }
            let titled = matches.filter { title != nil && candidates[$0].title == title }
            return titled.count == 1 ? titled[0] : nil
        }
        guard let title, !title.isEmpty else { return nil }
        let matches = candidates.indices.filter { candidates[$0].title == title }
        return matches.count == 1 ? matches[0] : nil
    }
}
