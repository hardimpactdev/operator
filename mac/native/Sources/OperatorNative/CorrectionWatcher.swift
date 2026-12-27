import ApplicationServices
import Carbon
import Foundation

/// A paste to watch, from ⌘V until it lands. `text` is what was pasted (after CursorInsertion).
struct CorrectionRequest {
    var requestId: String
    var text: String
    var pid: pid_t
    var appId: String
    var appName: String
}

/// The one or two words the user changed, and what they changed them to.
struct Correction: Equatable {
    var pasted: String
    var edited: String
}

/// What a check asks the system. Nil means no answer in time, which ends the watch.
struct CorrectionProbe {
    var secureInput: () -> Bool
    var frontmostPID: () -> pid_t?
    var focused: (pid_t) -> AXUIElement?
    var isSecureField: (AXUIElement) -> Bool?
    var length: (AXUIElement) -> Int?
    var string: (AXUIElement, CFRange) -> String?

    static let live = CorrectionProbe(
        secureInput: { IsSecureEventInputEnabled() },
        frontmostPID: { FrontmostPID.current(timeout: CorrectionWatcher.readTimeout) },
        focused: { pid in
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, CorrectionWatcher.readTimeout)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        },
        isSecureField: { element in
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value) {
            case .success: return value as? String == kAXSecureTextFieldSubrole
            case .noValue, .attributeUnsupported: return false
            default: return nil
            }
        },
        length: { element in
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &value) == .success else { return nil }
            return value as? Int
        },
        string: { CursorReader.stringForRange($0, location: $1.location, length: $1.length) })
}

/// Learn from corrections (opt-in): after a paste landed, looks a few times whether the user fixed
/// one or two of its words in the same field, and reports only those words.
///
/// Editor text never leaves this file: each check reads the pasted span and `margin` characters on
/// either side, compares in memory and drops the text. Between checks only the pasted transcript,
/// a hash and a length remain. Any doubt (another field or app, secure input, an unreadable field)
/// ends the watch. Nothing here is logged.
final class CorrectionWatcher {
    /// Seconds after the paste landed.
    static let checkpoints = [3.0, 7.0, 12.0]
    /// An edit must read the same twice, this far apart, so a half-typed word is not reported.
    static let stability = 1.2
    /// The baseline waits for the app to finish the paste, and stays off the paste's own path.
    static let settle = 0.25
    /// UTF-16 units read on either side of the pasted span.
    static let margin = 40
    static let readTimeout: Float = 0.05

    /// The field right after the paste, without its text.
    private struct Baseline {
        /// Hash of the text before the paste within `margin`.
        var before: Int
        /// How many UTF-16 units followed the paste.
        var tail: Int
    }
    private struct Watch {
        var request: CorrectionRequest
        var element: AXUIElement
        /// Where the pasted text starts, in UTF-16 units.
        var start: Int
        var baseline: Baseline?
    }
    private struct Slice {
        var before: [UInt16]
        /// From the paste's start to `margin` past where it ended.
        var text: [UInt16]
        /// The whole field's length.
        var count: Int
    }
    private enum Reading { case ended, unchanged, corrected(Correction) }

    private let probe: CorrectionProbe
    private let schedule: (Double, @escaping () -> Void) -> Void
    private let report: (CorrectionRequest, Correction) -> Void
    private var prepared: CorrectionRequest?
    private var active: Watch?
    /// Changes with every cancel, so checks already scheduled do nothing.
    private var generation = 0

    init(probe: CorrectionProbe = .live,
         schedule: @escaping (Double, @escaping () -> Void) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) },
         report: @escaping (CorrectionRequest, Correction) -> Void) {
        self.probe = probe; self.schedule = schedule; self.report = report
    }

    var isWatching: Bool { active != nil }

    // MARK: Lifecycle

    /// Before ⌘V: remembers the paste. Reads nothing.
    func prepare(_ request: CorrectionRequest) {
        cancel()
        guard !CursorReader.shouldSkip(bundleID: request.appId) else { return }
        prepared = request
    }

    /// The paste landed in `element` at `start`. Only schedules; the first read is `settle` later.
    func arm(requestId: String, element: AXUIElement, start: Int?) {
        guard let request = prepared, request.requestId == requestId else { return }
        prepared = nil
        guard let start, start >= 0 else { return }
        active = Watch(request: request, element: element, start: start)
        later(Self.settle) { [weak self] in self?.takeBaseline() }
        for time in Self.checkpoints {
            later(time) { [weak self] in self?.check(last: time == Self.checkpoints.last) }
        }
    }

    /// The paste did not land or was cancelled.
    func discard(requestId: String) {
        if prepared?.requestId == requestId { prepared = nil }
    }

    /// A new recording or paste, or the setting turned off.
    func cancel() {
        generation += 1
        prepared = nil
        active = nil
    }

    private func later(_ seconds: Double, _ step: @escaping () -> Void) {
        let current = generation
        schedule(seconds) { [weak self] in
            if self?.generation == current { step() }
        }
    }

    // MARK: Checks

    /// The pasted text must be in the field as sent. An app that rewrites it would look like the user.
    private func takeBaseline() {
        guard let watch = active, let slice = read(watch) else { cancel(); return }
        let pasted = Self.units(watch.request.text)
        guard slice.text.starts(with: pasted) else { cancel(); return }
        active?.baseline = Baseline(before: slice.before.hashValue, tail: slice.count - watch.start - pasted.count)
    }

    private func check(last: Bool) {
        switch compare() {
        case .ended: cancel()
        case .unchanged: if last { cancel() }
        case .corrected(let first):
            later(Self.stability) { [weak self] in
                guard let self else { return }
                switch self.compare() {
                case .corrected(let second) where second == first:
                    guard let request = self.active?.request else { return }
                    self.cancel()
                    self.report(request, first)
                case .ended: self.cancel()
                // Still typing: the next checkpoint looks again.
                default: if last { self.cancel() }
                }
            }
        }
    }

    private func compare() -> Reading {
        guard let watch = active, let baseline = watch.baseline, let slice = read(watch),
              // Text before the paste changed: the pasted span is no longer where it was.
              slice.before.hashValue == baseline.before else { return .ended }
        let end = slice.count - baseline.tail - watch.start
        let pasted = String(decoding: Self.units(watch.request.text), as: UTF16.self)
        return Self.correction(pasted: pasted, field: String(decoding: slice.text, as: UTF16.self), end: end)
            .map(Reading.corrected) ?? .unchanged
    }

    /// Asked before every read: the same app and the very same field, and nothing secret.
    private func allowed(_ watch: Watch) -> Bool {
        guard !probe.secureInput(), probe.frontmostPID() == watch.request.pid,
              let focused = probe.focused(watch.request.pid), CFEqual(focused, watch.element) else { return false }
        return probe.isSecureField(watch.element) == false
    }

    private func read(_ watch: Watch) -> Slice? {
        AXUIElementSetMessagingTimeout(watch.element, Self.readTimeout)
        guard allowed(watch), let count = probe.length(watch.element) else { return nil }
        let lower = max(0, watch.start - Self.margin)
        let upper = min(count, watch.start + watch.request.text.utf16.count + Self.margin)
        // An empty rest means the text is gone, for example a message that was sent.
        guard upper > watch.start, allowed(watch),
              let text = probe.string(watch.element, CFRange(location: lower, length: upper - lower)) else { return nil }
        let units = Self.units(text)
        guard units.count == upper - lower else { return nil }
        let split = watch.start - lower
        return Slice(before: Array(units[..<split]), text: Array(units[split...]), count: count)
    }

    // MARK: Comparison

    /// UTF-16 units with the spaces and line breaks web views substitute made plain. Keeps offsets.
    static func units(_ text: String) -> [UInt16] {
        text.utf16.map { unit in
            switch unit {
            case 0x00A0: 0x20
            case 0x000D, 0x2028, 0x2029: 0x0A
            default: unit
            }
        }
    }

    /// The one place where the pasted text differs, when one or two words there were respelled and
    /// the rest of the pasted text is untouched. `field` starts where the paste did; `end` is where
    /// the text after the paste starts now, in UTF-16 units, if only the pasted span changed.
    static func correction(pasted: String, field: String, end: Int) -> Correction? {
        let old = words(pasted), new = words(field)
        guard let first = zip(old, new).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset,
              pasted[..<old[first].startIndex] == field[..<new[first].startIndex] else { return nil }
        for (oldCount, newCount) in [(1, 1), (1, 2), (2, 1), (2, 2)] {
            guard first + oldCount <= old.count, first + newCount <= new.count else { continue }
            let from = old[first..<(first + oldCount)], to = new[first..<(first + newCount)]
            let was = pasted[from.first!.startIndex..<from.last!.endIndex]
            let now = field[to.first!.startIndex..<to.last!.endIndex]
            let rest = pasted[was.endIndex...], after = field[now.endIndex...]
            if rest.isEmpty {
                // Nothing pasted follows the word, so the length tells it from text typed after it.
                guard now.endIndex.utf16Offset(in: field) == end else { continue }
            } else {
                guard after.hasPrefix(rest) else { continue }
                let next = after.dropFirst(rest.count).first
                if rest.last!.isWordCharacter, next?.isWordCharacter == true { continue }
            }
            guard !was.contains(where: \.isNewline), !now.contains(where: \.isNewline),
                  isRespelling(from, to) else { return nil }
            return Correction(pasted: String(was), edited: String(now))
        }
        return nil
    }

    /// Words as Dictionary suggestions split them (OperatorCore `SpokenWords.tokens`).
    private static func words(_ text: String) -> [Substring] {
        text.matches(of: #/[\p{L}\p{N}]+(?:['’\-][\p{L}\p{N}]+)*/#).map(\.output)
    }

    /// Close enough to be the same words misheard (OperatorCore `SpokenWords.related`), word by word.
    /// When the number of words differs, a word was split or merged ("design kit" → "DesignKit"); if
    /// one word alone fits as well, the other was added or removed next to it.
    private static func isRespelling(_ old: ArraySlice<Substring>, _ new: ArraySlice<Substring>) -> Bool {
        func related(_ a: String, _ b: String) -> Bool { distance(a, b) <= max(a.count, b.count) / 2 + 1 }
        let from = old.map { $0.lowercased() }, to = new.map { $0.lowercased() }
        if from.count == to.count { return zip(from, to).allSatisfy(related) }
        let was = from.joined(), now = to.joined(), whole = distance(was, now)
        return related(was, now) && (from.count < to.count ? to.allSatisfy { distance(was, $0) > whole }
                                                           : from.allSatisfy { distance($0, now) > whole })
    }

    private static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in a.indices {
            var diagonal = row[0]
            row[0] = i + 1
            for j in b.indices {
                let above = row[j + 1]
                row[j + 1] = min(above + 1, row[j] + 1, diagonal + (a[i] == b[j] ? 0 : 1))
                diagonal = above
            }
        }
        return row[b.count]
    }
}

private extension Character {
    var isWordCharacter: Bool { isLetter || isNumber }
}
