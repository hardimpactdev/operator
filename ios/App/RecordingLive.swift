import ActivityKit
import Foundation
import UIKit

/// Shows the running dictation on the lock screen and in the Dynamic Island. Local only: no push token.
///
/// Four times a second the app publishes a snapshot of 19 bar heights from `LiveMotion`: the
/// VoiceMotion engine's taper, per-bar gains and delay taps, driven by the real 25 ms loudness on a
/// fixed dB scale, stepped every 20 ms, each bar's peak over the last 120 ms. In silence the bars
/// rest at the floor and nothing more is sent until speech returns. The widget oscillates every
/// bar to its new height over 1.05 s, staggered from the centre, so the row keeps moving between
/// updates. The maintainer chose the constants in the Island simulator (ios/design ?island, preset "Pick 1",
/// 2026-10-26); see ios/AGENTS.md, "Live Activity".
///
/// The system stops drawing an activity after roughly 600 updates, so after 300 sent updates the
/// rate halves and after 600 it quarters; a long dictation keeps a slow pulse instead of freezing.
@MainActor
enum RecordingLive {
    /// Publishes per second while the bars change.
    static let rate = 4
    /// Seconds between snapshots while the bars change.
    static var publishInterval: TimeInterval {
        #if DEBUG
        let value = UserDefaults.standard.double(forKey: "recordingLive.interval")
        if value > 0 { return max(0.03, value) }
        #endif
        return 1 / Double(rate)
    }
    /// Seconds the widget's move to a new snapshot lasts (350 ms × 3.0): moves overlap the next
    /// updates; WidgetKit caps a move at 2 s.
    static let glideDuration = 1.05
    /// Sent updates per activity after which the interval doubles, and quadruples (Polar's lock
    /// screen stopped drawing an activity after about 630 updates, 2026-10-26).
    static let slowAfter = 300
    static var effectiveInterval: TimeInterval {
        if activitySent >= 2 * slowAfter { return publishInterval * 4 }
        if activitySent >= slowAfter { return publishInterval * 2 }
        return publishInterval
    }
    /// Snapshots allowed in a burst; the budget refills at the publish rate, so the rate holds.
    static let burst: Double = 10
    static var sustainedRate: Double { 1 / publishInterval }
    /// After a pause, resume or start, the next meter snapshot waits this long, so the host
    /// applies the control change before meter updates arrive again (2026-10-07). With 0.5 s,
    /// a Stop tapped on the lock screen right after Resume was lost in the iOS 27 simulator
    /// (RenameScreensTests/testRecordingActivitySnapshot, 2026-10-25); one second works.
    static let controlHold: TimeInterval = 1

    private static var lastPush = -TimeInterval.infinity
    private static var lastPaused: Bool?
    private static var lastSubmitted: RecordingAttributes.ContentState?
    private static var timerOrigin: Date?
    private static var holdUntil = -TimeInterval.infinity
    private static var pendingUpdate: (Activity<RecordingAttributes>, ActivityContent<RecordingAttributes.ContentState>)?
    private static var updateTask: Task<Void, Never>?
    private static var nextActivityCheck = -TimeInterval.infinity
    /// Real 25 ms loudness from the recorder's samples.
    private static var windows = LoudnessWindows()
    /// The bars' engine, stepped every tick; snapshots carry its heights.
    private static var motion = LiveMotion()
    private static var heights: [Double] = []
    /// The speech level (0 silent ... 4 loud) of the last 40 publishes, for diagnostics.
    private static var speechLevels: [Double] = []
    /// The current activity: start uptime and updates sent and completed; the last 5 activities.
    private static var activityStart: TimeInterval?
    private static var activitySent = 0
    private static var activityCompleted = 0
    private static var activityHistory: [[String: Double]] = []
    /// Uptimes of the last 20 submissions, next to `loudness25` in diagnostics.
    private static var submitTimes: [Double] = []
    private static var sampledPaused: Bool?
    private static var lastLevel: Float = 0
    private static var budget = burst
    private static var budgetAt: TimeInterval?

    // Diagnostics: counts and intervals only, no audio, transcript or credentials.
    private static var diagnosticAt = -TimeInterval.infinity
    private static var sampleCount = 0
    private static var publishedCount = 0
    private static var overwrittenCount = 0
    private static var budgetWaitCount = 0
    private static var completedCount = 0
    private static var completedAt: TimeInterval = 0
    private static var completionIntervals: [Double] = []
    /// Milliseconds each `update` call took, last 20: shows whether one-in-flight limits the rate.
    private static var updateDurations: [Double] = []
    /// Milliseconds between microphone buffers, last 20.
    private static var bufferIntervals: [Double] = []
    private static var submitIntervals: [Double] = []
    private static var lastArrival: TimeInterval?
    private static var locked: Bool { !UIApplication.shared.isProtectedDataAvailable }

    #if DEBUG
    /// The snapshot the next publish would carry, for unit tests.
    static func contentForCheck(paused: Bool = false) -> RecordingAttributes.ContentState {
        content(paused: paused, elapsed: 0)
    }
    /// Every submitted state with its uptime, and every completed update, for the synthetic check.
    static var onSubmit: ((RecordingAttributes.ContentState, TimeInterval) -> Void)?
    static var onComplete: ((TimeInterval) -> Void)?
    #endif

    /// Keys of the 2026-10-25/26 Live Activity experiments (builds 11-26), removed on launch.
    static func removeLegacyDefaults() {
        for store in [UserDefaults.standard, Shared.defaults] {
            for key in store.dictionaryRepresentation().keys
            where key.hasPrefix("island.") || key.hasPrefix("liveActivity.") || key.hasPrefix("callKit.") {
                store.removeObject(forKey: key)
            }
        }
    }

    /// One meter reading, every 20 ms while recording. `audioAge` is how long ago the microphone
    /// last delivered audio; older than `LoudnessWindows.staleAfter` counts as silence.
    static func sample(level: Float, audioAge: TimeInterval, paused: Bool,
                       now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if sampledPaused != paused {
            motion = LiveMotion()
            sampledPaused = paused
        }
        // The real 25 ms loudness; its windows fall to the floor when audio is stale.
        let stale = audioAge > LoudnessWindows.staleAfter
        heights = paused ? LiveMotion.floor : motion.step(now: now, loudness: windows.newest(8))
        if !paused {
            let arrival = now - audioAge
            if let lastArrival, arrival - lastArrival > 0.001 { record(&bufferIntervals, arrival - lastArrival) }
            if lastArrival == nil || arrival - lastArrival! > 0.001 { lastArrival = arrival }
        }
        lastLevel = stale ? 0 : level
        sampleCount += 1
        writeDiagnostics(now: now)
    }

    /// Real 25 ms loudness windows from the recorder (or the synthetic check), every tick.
    static func ingest(_ measured: [(end: TimeInterval, rms: Float)], paused: Bool,
                       now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if paused {
            windows.clear()
            return
        }
        for window in measured { windows.add(end: window.end, rms: window.rms) }
        windows.expireStale(now: now)
    }

    private static func writeDiagnostics(now: TimeInterval) {
        guard now - diagnosticAt >= 1 else { return }
        diagnosticAt = now
        // One bounded snapshot each second, in the app's standard defaults.
        UserDefaults.standard.set([
            "time": Date().timeIntervalSince1970,
            "appState": UIApplication.shared.applicationState.rawValue,
            "locked": locked,
            "samples": sampleCount,
            "level": Double(lastLevel),
            "publishInterval": publishInterval,
            "effectiveInterval": effectiveInterval,
            "publishedUpdates": publishedCount,
            "completedUpdates": completedCount,
            "overwrittenUpdates": overwrittenCount,
            "budget": budget,
            "budgetWaits": budgetWaitCount,
            "lastCompletedAge": completedAt == 0 ? -1 : now - completedAt,
            // Milliseconds, last 20 each.
            "submitIntervals": submitIntervals,
            "completionIntervals": completionIntervals,
            "updateDurations": updateDurations,
            "bufferIntervals": bufferIntervals,
            // The last two seconds of real 25 ms loudness (0...100), newest last, ending at
            // `loudnessEnd` (uptime), and the uptimes of the last 20 submissions.
            "loudness25": Array(windows.values.suffix(80)).map(Int.init),
            "loudnessEnd": windows.newestEnd ?? -1,
            "submitTimes": submitTimes,
            // Speech level (0 silent ... 4 loud) of the last 40 publishes.
            "talkingLevels": speechLevels,
            // The current activity and the last 5: start uptime, updates sent and completed, seconds.
            "activity": ["start": activityStart ?? -1, "sent": Double(activitySent), "completed": Double(activityCompleted),
                         "elapsed": activityStart.map { now - $0 } ?? -1],
            "activities": activityHistory,
        ], forKey: "diagnostics.liveActivity")
    }

    static var heightScale: Double { RecordingAttributes.barHeightScale }

    private static func content(paused: Bool, elapsed: TimeInterval) -> RecordingAttributes.ContentState {
        let snapshot = paused || heights.isEmpty ? LiveMotion.floor : heights
        return RecordingAttributes.ContentState(paused: paused, elapsed: elapsed,
              bars: paused ? nil : snapshot.map { UInt8(min(255, max(0, ($0 * heightScale).rounded()))) },
              heightAnimation: min(2, glideDuration),
              timerOrigin: timerOrigin ?? Date().addingTimeInterval(-max(0, elapsed)))
    }

    static func sync(recording: Bool, paused: Bool, elapsed: TimeInterval) {
        // Use uptime so clock changes cannot stall updates.
        let now = ProcessInfo.processInfo.systemUptime
        guard recording else {
            closeActivityRecord(now: now)
            reset()
            for activity in Activity<RecordingAttributes>.activities {
                Task { await activity.end(nil, dismissalPolicy: .immediate) }
            }
            return
        }
        budget = min(burst, budget + (now - (budgetAt ?? now)) * sustainedRate)
        budgetAt = now
        let controlChanged = lastPaused != paused
        if !controlChanged {
            // A snapshot goes out at once after silence (speech onset), then at most one per
            // interval while the budget lasts, then at the sustained rate.
            if now < holdUntil || now - lastPush < effectiveInterval - 0.0001 { return }
            guard budget >= 1 else {
                budgetWaitCount += 1
                return
            }
        } else {
            if lastPaused != nil {
                motion = LiveMotion()
                windows.clear()
                sampledPaused = paused
            }
            timerOrigin = Date().addingTimeInterval(-max(0, elapsed))
            holdUntil = now + controlHold
        }
        if lastSubmitted == nil, now < nextActivityCheck { return }
        let state = content(paused: paused, elapsed: elapsed)
        if !controlChanged, let previous = lastSubmitted, previous.bars == state.bars, now < nextActivityCheck {
            return
        }
        // Reconcile occasionally even in silence, in case the system ended the activity.
        nextActivityCheck = now + 1
        let current = Activity<RecordingAttributes>.activities
        if let activity = current.first(where: { $0.activityState == .active }) ?? current.first {
            // A control also supplies the current timer origin when adopting an existing activity.
            if !controlChanged, let previous = lastSubmitted, previous.bars == state.bars { return }
            budget = max(0, budget - 1)
            submit(state, to: activity, now: now)
            return
        }
        start(elapsed: elapsed, paused: paused, state: state, now: now)
    }

    private static func reset() {
        nextActivityCheck = -.infinity
        windows = LoudnessWindows()
        motion = LiveMotion()
        heights = []
        speechLevels = []
        sampledPaused = nil
        lastLevel = 0
        lastPaused = nil
        lastSubmitted = nil
        timerOrigin = nil
        pendingUpdate = nil
        holdUntil = -.infinity
        lastPush = -.infinity
        budget = burst
        budgetAt = nil
    }

    private static func openActivityRecord(now: TimeInterval) {
        activityStart = now
        activitySent = 0
        activityCompleted = 0
    }

    private static func closeActivityRecord(now: TimeInterval) {
        guard let start = activityStart else { return }
        activityHistory.append(["start": start, "sent": Double(activitySent), "completed": Double(activityCompleted), "elapsed": now - start])
        if activityHistory.count > 5 { activityHistory.removeFirst() }
        activityStart = nil
    }

    private static func submit(_ state: RecordingAttributes.ContentState, to activity: Activity<RecordingAttributes>, now: TimeInterval) {
        if lastPush.isFinite { record(&submitIntervals, now - lastPush) }
        lastPush = now
        lastPaused = state.paused
        recordSpeech(paused: state.paused)
        lastSubmitted = state
        publishedCount += 1
        activitySent += 1
        submitTimes.append((now * 1000).rounded() / 1000)
        if submitTimes.count > 20 { submitTimes.removeFirst() }
        #if DEBUG
        onSubmit?(state, now)
        #endif
        update(activity, content: ActivityContent(state: state, staleDate: nil))
    }

    private static func recordSpeech(paused: Bool) {
        guard !paused else { return }
        speechLevels.append(Double(SpeechLevel.level(windows.newest(8))))
        if speechLevels.count > 40 { speechLevels.removeFirst() }
    }

    private static func record(_ list: inout [Double], _ seconds: TimeInterval) {
        list.append((seconds * 1000).rounded())
        if list.count > 20 { list.removeFirst(list.count - 20) }
    }

    /// Keep one ActivityKit update in flight. A slow host gets the newest snapshot,
    /// instead of a backlog that can replay old frames or overwrite a pause/resume change.
    private static func update(_ activity: Activity<RecordingAttributes>, content: ActivityContent<RecordingAttributes.ContentState>) {
        if pendingUpdate != nil { overwrittenCount += 1 }
        pendingUpdate = (activity, content)
        guard updateTask == nil else { return }
        updateTask = Task {
            while let (activity, content) = pendingUpdate {
                pendingUpdate = nil
                let began = ProcessInfo.processInfo.systemUptime
                await activity.update(content)
                let done = ProcessInfo.processInfo.systemUptime
                record(&updateDurations, done - began)
                if completedAt > 0 { record(&completionIntervals, done - completedAt) }
                completedCount += 1
                activityCompleted += 1
                completedAt = done
                #if DEBUG
                onComplete?(done)
                #endif
            }
            updateTask = nil
        }
    }

    private static func start(elapsed: TimeInterval, paused: Bool, state: RecordingAttributes.ContentState, now: TimeInterval) {
        // A bundle without the key (the dictation test host) is always refused, by a synchronous
        // call that can hold the main thread for seconds after quick starts. The app has the key.
        guard Bundle.main.object(forInfoDictionaryKey: "NSSupportsLiveActivities") as? Bool == true,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        lastPush = now
        lastPaused = paused
        holdUntil = now + controlHold
        let origin = Date().addingTimeInterval(-max(0, elapsed))
        do {
            _ = try Activity.request(
                attributes: RecordingAttributes(started: origin),
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil
            )
            recordSpeech(paused: paused)
            lastSubmitted = state
            publishedCount += 1
            openActivityRecord(now: now)
            activitySent = 1
            #if DEBUG
            onSubmit?(state, now)
            #endif
        } catch {
            Diagnostics.note("Lock-screen recording could not start: \(error.localizedDescription)")
        }
    }
}

/// How loud the voice is right now, for diagnostics: the loudest 25 ms window of the last 200 ms,
/// graded 0 (silent) to `levels` (loud) on the fixed dB scale. A window at the floor (-48 dBFS,
/// value 0) is silence: the comparison is strict, so silence never grades as speech.
enum SpeechLevel {
    static let speechDB = -48.0
    static let loudDB = -12.0
    static let levels = 4

    /// The loudness window value (0...100 on -48...-12 dBFS) as dBFS.
    static func decibels(_ value: UInt8) -> Double {
        Double(LoudnessWindows.floorDB) + Double(value) / Double(LoudnessWindows.scale) * Double(LoudnessWindows.fullDB - LoudnessWindows.floorDB)
    }

    static func level(_ loudness: [UInt8]) -> Int {
        let peak = loudness.max() ?? 0
        guard peak > 0 else { return 0 }
        let db = decibels(peak)
        guard db > speechDB else { return 0 }
        let fraction = min(1, (db - speechDB) / max(1, loudDB - speechDB))
        return min(levels, 1 + Int(fraction * Double(levels - 1)))
    }
}

/// The Live Activity's bars: VoiceMotion's 19-bar taper, per-bar gains and delay taps, driven by
/// the real 25 ms loudness on a fixed dB scale (-48 dBFS → 0, -12 dBFS → 1; the footer's
/// peak-normalised level fills the bars on every word). The 0...1 loudness is multiplied by `gain`
/// and expanded around 0.5 (`expand`, exponent `contrast`: quiet down, loud up); a window at the
/// floor is cut to 0, so silence settles every bar at `VoiceMotion.width`. Every bar has the same
/// attack and release (VoiceMotion's rates by bar % 4 let some bars drop far more than others
/// between 4 Hz samples); the delay taps and gains keep the character. The profile lifts the edges
/// (`edge`) so the outer bars are not nearly flat. A snapshot takes each bar's highest point over
/// the last 120 ms, so syllables between snapshots still show. The footer is unchanged.
struct LiveMotion {
    static let count = VoiceMotion.count
    static let floor = [Double](repeating: VoiceMotion.width, count: count)
    /// Snapshot statistic: each bar's maximum over this many 20 ms ticks (120 ms).
    static let peakTicks = 6
    static let gain = 1.5
    static let contrast = 1.6
    static let attack = 30.0
    static let release = 12.0 * 5.0
    static let edge = 0.15
    private static let gains = [0.7, 1, 0.52, 0.9, 0.62, 1, 0.48, 0.86, 0.64, 1, 0.55, 0.92, 0.46, 1, 0.68, 0.88, 0.54, 1, 0.72]

    private var levels = [Double](repeating: 0, count: count)
    private var recent: [[Double]] = []
    private var previous: TimeInterval?

    /// Expansion around 0.5 with exponent `c`: below 0.5 → 0.5 × (2v)^c, above → 1 − 0.5 × (2(1 − v))^c.
    static func expand(_ v: Double, _ c: Double) -> Double {
        v < 0.5 ? 0.5 * pow(2 * v, c) : 1 - 0.5 * pow(2 * (1 - v), c)
    }

    /// One 20 ms step. `loudness`: the newest 25 ms windows, oldest first, 0...`LoudnessWindows.scale`.
    /// Returns the bar heights in points (`VoiceMotion.width`...`VoiceMotion.maxHeight`).
    mutating func step(now: TimeInterval, loudness: [UInt8]) -> [Double] {
        let dt = max(0, min(0.1, now - (previous ?? now)))
        previous = now
        func value(back: Int) -> Double {
            guard back < loudness.count else { return 0 }
            let raw = loudness[loudness.count - 1 - back]
            guard raw > 0 else { return 0 }  // at the floor (the speech threshold): silence
            return Self.expand(min(1, Self.gain * Double(raw) / Double(LoudnessWindows.scale)), Self.contrast)
        }
        let heights = (0..<Self.count).map { i -> Double in
            let target = value(back: 0) * 0.3 + value(back: VoiceMotion.delays[i]) * 0.7
            let rate = target > levels[i] ? Self.attack : Self.release
            levels[i] += (target - levels[i]) * (1 - exp(-dt * rate))
            let profile = Self.edge + (1 - Self.edge) * pow(sin(Double(i) * .pi / 18), 1.3)
            return VoiceMotion.width + profile * Self.gains[i] * (VoiceMotion.maxHeight - VoiceMotion.width) * levels[i]
        }
        recent.append(heights)
        if recent.count > Self.peakTicks { recent.removeFirst(recent.count - Self.peakTicks) }
        return (0..<Self.count).map { i in recent.map { $0[i] }.max() ?? VoiceMotion.width }
    }
}
