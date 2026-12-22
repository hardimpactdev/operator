import CoreGraphics
import Foundation

/// The space bar trackpad's motion, after Apple's keyboard (UIKitCore in iOS 26.2:
/// `_UIKeyboardTextSelectionInteraction` and `_UICubicPolyTangent keyboardTrackpadCurve`).
///
/// Apple's rules:
/// - Space held for 0.375 s starts it; 0.4 s more when a key was released less than 0.375 s
///   before, so fast typing does not start it.
/// - The cursor then follows the finger point for point, in both directions at once, from where
///   the finger is at that moment.
/// - Each move adds extra travel: the move times a gain that grows with its speed. So a slow drag
///   places the cursor exactly and a fast one crosses the text.
///
/// This type is the finger's side of it: how long to hold, and how far a move carries.
/// TrackpadCursor turns that travel into a place in the text.
struct TrackpadMotion {
    static let holdDelay: TimeInterval = 0.375
    static let typingDelay: TimeInterval = 0.4
    /// Sideways half as fast again as Apple's point-for-point travel. Up and
    /// down stays Apple's: a line is a big step.
    static let speed: CGFloat = 1.5

    private var last: CGPoint
    private var lastTime: TimeInterval

    init(at point: CGPoint, time: TimeInterval) {
        last = point
        lastTime = time
    }

    /// How long space must be held, given when the last key was released.
    static func delay(sinceLastKey gap: TimeInterval) -> TimeInterval {
        gap < holdDelay ? holdDelay + typingDelay : holdDelay
    }

    /// The finger moved: the cursor's travel in points, with Apple's gain for the move's speed.
    mutating func move(to point: CGPoint, time: TimeInterval) -> CGVector {
        let dx = point.x - last.x, dy = point.y - last.y
        // Apple's curve takes the distance per touch event; its events arrive 60 times a second.
        // Counted per 1/60 s here, so a 120 Hz screen moves the cursor as far as a 60 Hz one.
        let frames = max(time - lastTime, 1.0 / 240) * 60
        let factor = 1 + Self.gain(hypot(dx, dy) / frames)
        last = point
        lastTime = time
        return CGVector(dx: dx * factor * Self.speed, dy: dy * factor)
    }

    /// Apple's gain for a move of `distance` points in one 60 Hz frame: (0.2 d)² up to 2 pt, its
    /// tangent line up to 5 pt, then a square root that leaves that line smoothly.
    /// 1 pt: 0.04. 2 pt: 0.16. 5 pt: 0.64. 10 pt: 1.2. 20 pt: 1.9.
    static func gain(_ distance: CGFloat) -> CGFloat {
        let gain: CGFloat = 0.2, lineFrom: CGFloat = 2, rootFrom: CGFloat = 5
        func parabola(_ x: CGFloat) -> CGFloat { (gain * x) * (gain * x) }
        guard distance > lineFrom else { return parabola(distance) }
        let slope = 2 * gain * gain * lineFrom
        guard distance > rootFrom else { return parabola(lineFrom) + slope * (distance - lineFrom) }
        let atRoot = parabola(lineFrom) + slope * (rootFrom - lineFrom)
        return (atRoot * atRoot + 2 * slope * atRoot * (distance - rootFrom)).squareRoot()
    }
}
