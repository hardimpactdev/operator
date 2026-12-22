import Foundation

/// The recording pill's phase.
public enum OverlayPhase: String, Sendable, CaseIterable {
    case hidden, arming, recording, transcribing, loading
}

/// What the recording overlay and the status card's voice bars show (Rust overlay.rs `Snapshot`).
public struct OverlayState: Sendable, Equatable {
    public var phase: OverlayPhase = .hidden
    /// Microphone level 0–1 (every 20 ms while recording).
    public var level: Double = 0
    /// Nineteen band levels for the waveform, low on the left. Empty before the first frame.
    public var bands: [Double] = []
    /// Live words while recording (Stream text). Empty keeps the pill alone.
    public var text: String = ""
    /// Bumps on every change except a meter level.
    public var revision: UInt64 = 0
    /// Bumps on every phase command; a deferred hide applies only while it is unchanged.
    public var generation: UInt64 = 0
    /// Bumps each time the pill goes from hidden to shown: place it on the pointer's screen then.
    public var presentation: UInt64 = 0
    /// When the processing phase began (seconds on the machine's clock).
    public var processingStarted: Double?

    public init() {}

    /// The panel size in points: the 124 × 44 pill with 12 points of padding, or room for words.
    public var size: (width: Double, height: Double) { text.isEmpty ? (148, 68) : (420, 128) }
    public var isVisible: Bool { phase != .hidden }
}

/// The overlay's state rules without AppKit (port of overlay.rs `apply`): operator-native's
/// `feedback` phases, meter `level`s and the speech worker's `streamText`. Processing stays visible
/// for at least `minimumProcessing` seconds without delaying paste: a `complete` that arrives
/// sooner asks the caller to hide later, and a generation counter keeps that late hide from
/// hiding a newer recording. Cancellation and errors hide at once.
public struct OverlayMachine: Sendable, Equatable {
    public static let minimumProcessing: Double = 0.25

    public private(set) var state = OverlayState()

    public init() {}

    public enum Update: Sendable, Equatable {
        /// Nothing changed.
        case none
        /// The state changed; `shown` when the pill just appeared.
        case changed(shown: Bool)
        /// Only the meter level and bands changed (every 20 ms while recording). Phase observers
        /// need not hear about it; the bars read levels without observation.
        case level
        /// `complete` during the minimum processing time: call `hide(generation:)` after `delay`.
        case hideLater(delay: Double, generation: UInt64)
    }

    /// A `feedback` phase (`arming`, `recording`, `transcribing`, `loading`, `complete`,
    /// `cancelled`, `error`, `hidden`; anything else hides) at `now` seconds.
    public mutating func feedback(_ phaseName: String, now: Double) -> Update {
        state.generation += 1
        if phaseName == "complete", let started = state.processingStarted {
            let remaining = Self.minimumProcessing - (now - started)
            if remaining > 0 { return .hideLater(delay: remaining, generation: state.generation) }
        }
        let phase = OverlayPhase(rawValue: phaseName).flatMap { $0 == .hidden ? nil : $0 } ?? .hidden
        let shown = phase != .hidden && state.phase == .hidden
        if shown { state.presentation += 1 }
        if phase != state.phase { state.processingStarted = phase == .transcribing ? now : nil }
        state.phase = phase
        state.level = 0
        state.bands = []
        if phase != .recording { state.text = "" }
        state.revision += 1
        return .changed(shown: shown)
    }

    /// The deferred hide of a `complete`: applies only while no newer phase arrived.
    public mutating func hide(generation: UInt64, now: Double) -> Update {
        guard generation == state.generation else { return .none }
        return feedback("hidden", now: now)
    }

    /// A meter `level` event: only while recording. It leaves `revision` alone: a level is not a
    /// change that the pill's phase or words depend on.
    public mutating func level(_ level: Double, bands: [Double]) -> Update {
        guard state.phase == .recording else { return .none }
        state.level = min(1, max(0, level))
        state.bands = bands.map { min(1, max(0, $0)) }
        return .level
    }

    mutating func clearPreview() -> Update {
        guard !state.text.isEmpty else { return .none }
        state.text = ""
        state.revision += 1
        return .changed(shown: false)
    }

    /// A `streamText` event: only while recording; empty or unchanged words change nothing.
    public mutating func streamText(_ text: String) -> Update {
        guard state.phase == .recording else { return .none }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, words != state.text else { return .none }
        state.text = words
        state.revision += 1
        return .changed(shown: false)
    }
}
