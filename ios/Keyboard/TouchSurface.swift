import SwiftUI
import UIKit

/// One UIKit view over all keys that handles every finger, as real keyboards do (SwiftUI buttons lost
/// fast taps and ignored the gaps):
/// - a touch belongs to the nearest key (KeyboardLayout.key(at:)), gaps and edges included;
/// - feedback on touch-down; shift and 123 act on touch-down;
/// - letters are typed on lift, as the key under the finger then; a new finger landing first types
///   the letter still held (rollover), so fast typing loses nothing;
/// - top-row letters: swipe down for the number; delete held repeats, by characters and then by
///   words (HeldDelete: Apple's timing); space held is the trackpad
///   (TrackpadMotion: Apple's hold time and acceleration); a swipe down on return previews the
///   recording keys and starts dictation only if it is still past the threshold on release.
struct TouchSurface: UIViewRepresentable {
    let model: KeyboardModel
    let keys: [KeySpec]

    func makeUIView(context: Context) -> KeyTouchView {
        let view = KeyTouchView()
        view.model = model
        view.keys = keys
        return view
    }

    func updateUIView(_ view: KeyTouchView, context: Context) {
        view.model = model
        view.keys = keys
    }
}

final class KeyTouchView: UIView {
    weak var model: KeyboardModel?
    var keys: [KeySpec] = []

    private final class Track {
        var key: KeySpec
        let start: CGPoint
        /// Where the finger is now: the trackpad starts from here, not from touch-down.
        var point: CGPoint
        var committed = false
        var swipedDown = false
        /// Set once space has been held long enough.
        var trackpad: TrackpadMotion?
        /// The return-key swipe has passed the small arming distance. Progress is how far it is
        /// toward a full preview (0...1). Dictation starts only on release, past the threshold.
        var dictating = false
        var dictateProgress: CGFloat = 0
        var timer: Timer?
        /// Delete held down.
        var delete: HeldDeleteTimer?
        init(key: KeySpec, start: CGPoint) { self.key = key; self.start = start; point = start }
    }

    private var tracks: [ObjectIdentifier: Track] = [:]
    private static let swipeDistance: CGFloat = 16
    /// A downward move this far, and more down than sideways, starts the preview. A shorter move
    /// is still a tap (a newline).
    private static let dictateArm: CGFloat = 6
    /// When the last finger left a key (system uptime), for the trackpad's hold time.
    private var lastKeyUp: TimeInterval = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        // Nearly invisible, not clear: a fully clear area can count as empty for touch delivery,
        // and the gaps between keys must take touches too.
        backgroundColor = UIColor(white: 0, alpha: 0.012)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        model?.keyboardWidth = bounds.width
    }

    /// The keys left the screen under a finger (the emoji view opened, the keyboard hid): no touch
    /// end may follow, so nothing held keeps running.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window == nil, !tracks.isEmpty else { return }
        for track in tracks.values {
            track.timer?.invalidate()
            track.delete?.stop()
            if track.trackpad != nil { model?.trackpadEnded() }
        }
        tracks = [:]
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }
        for touch in touches {
            // Rollover: a letter still held is typed now, before the new one.
            for other in tracks.values where !other.committed { commitIfCharacter(other) }
            let point = touch.location(in: self)
            guard let key = KeyboardLayout.key(at: point, in: keys) else { continue }
            let track = Track(key: key, start: point)
            tracks[ObjectIdentifier(touch)] = track
            model.tapped()
            switch key.kind {
            case .shift:
                model.shiftTapped()
                track.committed = true
            case .numbers:
                model.toggleNumbers()
                track.committed = true
            case .delete:
                track.committed = true
                let hold = HeldDeleteTimer()
                hold.start(model)
                track.delete = hold
            case .space:
                let delay = TrackpadMotion.delay(sinceLastKey: touch.timestamp - lastKeyUp)
                track.timer = Self.timer(after: delay) { [weak model] in
                    track.trackpad = TrackpadMotion(at: track.point, time: ProcessInfo.processInfo.systemUptime)
                    model?.trackpadBegan()
                    model?.tapped()
                }
            case .emoji:
                model.toggleEmoji()
                track.committed = true
            case .character, .returnKey, .done, .barCancel, .barPause, .barStop:
                break
            }
            model.press(key.id)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }
        for touch in touches {
            guard let track = tracks[ObjectIdentifier(touch)], !track.committed || track.trackpad != nil else { continue }
            let point = touch.location(in: self)
            track.point = point
            if track.trackpad != nil {
                // Every sample iOS has for this frame, so a fast drag keeps its true speed.
                var travel = CGVector.zero
                for sample in event?.coalescedTouches(for: touch) ?? [touch] {
                    guard let step = track.trackpad?.move(to: sample.location(in: self), time: sample.timestamp) else { continue }
                    travel.dx += step.dx
                    travel.dy += step.dy
                }
                model.trackpadMoved(dx: travel.dx, dy: travel.dy)
                continue
            }
            if case .returnKey = track.key.kind {
                let dx = point.x - track.start.x
                let dy = point.y - track.start.y
                if !track.dictating && (dy < Self.dictateArm || dy <= abs(dx)) { continue }
                track.dictating = true
                let progress = max(0, min(1, dy / KeyboardMetrics.dictateTravel))
                track.dictateProgress = progress
                model.scrubDictate(progress)
                continue
            }
            if case .character(_, .some) = track.key.kind, track.key.row == 0 {
                let down = point.y - track.start.y > Self.swipeDistance
                if down != track.swipedDown {
                    track.swipedDown = down
                    model.swipedKey = down ? track.key.id : nil
                }
                if down { continue }
            }
            // Letters follow the finger: the key under it at lift is typed.
            if case .character = track.key.kind, let now = KeyboardLayout.key(at: point, in: keys), now.id != track.key.id,
               case .character = now.kind {
                model.release(track.key.id)
                track.key = now
                model.press(now.id)
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }
        for touch in touches {
            guard let track = tracks.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            track.timer?.invalidate()
            track.delete?.stop()
            model.release(track.key.id)
            lastKeyUp = touch.timestamp
            if track.trackpad != nil {
                // No last move from the lift itself: a finger rolls as it leaves the glass.
                model.trackpadEnded()
                continue
            }
            if track.dictating {
                model.finishDictateScrub(commit: track.dictateProgress >= KeyboardMetrics.dictateCommit)
                continue
            }
            guard !track.committed else { continue }
            switch track.key.kind {
            case .character:
                commitIfCharacter(track)
            case .space:
                model.space()
            case .returnKey:
                model.returnKey()
            case .done:
                model.setEmoji(false)
            case .barCancel:
                model.cancelDictation()
            case .barPause:
                model.togglePause()
            case .barStop:
                model.stopDictation()
            case .shift, .numbers, .delete, .emoji:
                break
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model else { return }
        for touch in touches {
            guard let track = tracks.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            track.timer?.invalidate()
            track.delete?.stop()
            model.release(track.key.id)
            if track.trackpad != nil { model.trackpadEnded() }
            if track.dictating { model.settleDictate() }
        }
        model.swipedKey = nil
    }


    /// A timer in the common run loop modes: ordinary scheduled timers can wait while iOS tracks a
    /// touch, which kept the trackpad (hold space) from ever starting.
    private static func timer(after interval: TimeInterval, repeats: Bool = false, _ action: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in MainActor.assumeIsolated { action() } }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func commitIfCharacter(_ track: Track) {
        guard let model, case .character(let character, let number) = track.key.kind, !track.committed else { return }
        track.committed = true
        if track.swipedDown, let number {
            model.type(number)
            model.swipedKey = nil
        } else {
            model.type(character)
        }
    }
}

/// Delete held down: the touch deletes a character, then HeldDelete's repeats follow until `stop`.
@MainActor
final class HeldDeleteTimer {
    private var timer: Timer?
    private var count = 0

    func start(_ model: KeyboardModel) {
        stop()
        count = 0
        model.deleteBackward()
        schedule(HeldDelete.firstDelay, model)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// In the common run loop modes: an ordinary timer can wait while iOS tracks a touch.
    private func schedule(_ delay: TimeInterval, _ model: KeyboardModel) {
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self, weak model] _ in
            MainActor.assumeIsolated {
                guard let self, let model else { return }
                if HeldDelete.deletesWords(at: self.count) {
                    model.deleteWords(HeldDelete.wordsPerRepeat)
                } else {
                    model.deleteBackward()
                }
                let next = HeldDelete.interval(after: self.count)
                self.count += 1
                self.schedule(next, model)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}

/// The handle's touch area: a tap switches between the full and the minimal
/// keyboard; a swipe down minimizes and a swipe up maximizes, with a haptic the moment it takes
/// effect. One switch per touch. Only the bar and the padding above and below it take the touch.
/// UIKit, as TouchSurface: SwiftUI's button took too few touches.
struct HandleSurface: UIViewRepresentable {
    let model: KeyboardModel

    func makeUIView(context: Context) -> HandleView {
        let view = HandleView()
        view.model = model
        return view
    }

    func updateUIView(_ view: HandleView, context: Context) {
        view.model = model
    }
}

final class HandleView: UIView {
    weak var model: KeyboardModel?
    /// How far a finger travels before a swipe counts (and before a tap stops being one).
    static let swipeDistance: CGFloat = 18
    private var start: CGPoint?
    private var done = false
    private let haptics = UIImpactFeedbackGenerator(style: .medium)

    /// The drawn bar. Touches land on this column only: the bar and the padding above and below it.
    static let barWidth: CGFloat = 36

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.black.withAlphaComponent(0.001)
        isMultipleTouchEnabled = false
    }

    /// The band is as wide as the keyboard. Only the bar's column takes a tap or a swipe.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let column = CGRect(x: (bounds.width - Self.barWidth) / 2, y: 0, width: Self.barWidth, height: bounds.height)
        return column.contains(point)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        start = touches.first?.location(in: self)
        done = false
        haptics.prepare()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model, let start, !done, let point = touches.first?.location(in: self) else { return }
        let dy = point.y - start.y
        // Down minimizes, up maximizes; a swipe the other way does nothing.
        if dy > Self.swipeDistance, !model.minimal { switchTo(true) }
        else if dy < -Self.swipeDistance, model.minimal { switchTo(false) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        defer { start = nil }
        guard let model, let start, !done, let point = touches.first?.location(in: self) else { return }
        if hypot(point.x - start.x, point.y - start.y) < Self.swipeDistance { switchTo(!model.minimal) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        start = nil
    }

    private func switchTo(_ minimal: Bool) {
        done = true
        if model?.fullAccess == true { haptics.impactOccurred() }
        model?.setMinimal(minimal)
    }
}
