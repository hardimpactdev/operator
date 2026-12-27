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
    var selection: (AXUIElement) -> CFRange?
    /// Calls back with each newly focused element of the app, or nil when the app loses the front,
    /// until the returned object goes away. Nil when the app cannot be observed.
    var observeFocus: (pid_t, @escaping (AXUIElement?) -> Void) -> AnyObject?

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
        string: { CursorReader.stringForRange($0, location: $1.location, length: $1.length) },
        selection: { element in
            var value: CFTypeRef?
            var range = CFRange()
            guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
            return range
        },
        observeFocus: { FocusObservation(pid: $0, changed: $1) })
}

/// The app's own focus notifications, so a quick trip to another field is seen between two reads.
final class FocusObservation {
    private let changed: (AXUIElement?) -> Void
    private var observer: AXObserver?

    init?(pid: pid_t, changed: @escaping (AXUIElement?) -> Void) {
        self.changed = changed
        let callback: AXObserverCallback = { _, element, notification, context in
            guard let context else { return }
            let observation = Unmanaged<FocusObservation>.fromOpaque(context).takeUnretainedValue()
            observation.changed(notification as String == kAXFocusedUIElementChangedNotification ? element : nil)
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, CorrectionWatcher.readTimeout)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXFocusedUIElementChangedNotification, kAXApplicationDeactivatedNotification] {
            guard AXObserverAddNotification(observer, app, name as CFString, context) == .success else { return nil }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    deinit {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
    }
}

/// The selected text a paste replaced. An undo brings it back into the pasted span, where it must not
/// pass for a correction.
struct ReplacedText {
    /// In UTF-16 units.
    var length: Int
    /// Hashes of its words in order. Nil when it could not be read before the paste landed.
    var words: [Int]?

    /// Whether `edited` can be this text brought back, alone or with something typed at one end.
    /// `changed`: the words of `edited` in question. A word that merely occurs in both is no sign of it.
    func isBack(in edited: String, words new: [Substring], changed: Range<Int>) -> Bool {
        if let words {
            let now = new.map(\.hashed)
            return !words.isEmpty && (now.starts(with: words) && changed.lowerBound < words.count
                || now.reversed().starts(with: words.reversed()) && changed.upperBound > now.count - words.count)
        }
        // Only its length is known: could it hold every word?
        let units = Array(edited.utf16)
        return length <= units.count && [units.dropFirst(length), units.dropLast(length)].contains {
            !String(decoding: $0, as: UTF16.self).contains { $0.isLetter || $0.isNumber }
        }
    }
}

private extension Substring {
    var hashed: Int { String(self).hashValue }
}

/// Learn from corrections (opt-in): after a paste landed, looks a few times whether the user fixed
/// one or two of its words in the same field, and reports only those words.
///
/// Editor text never leaves this file: each check reads the pasted span and `margin` characters on
/// either side, compares in memory and drops the text. Between checks only the pasted transcript,
/// hashes and lengths remain. Any doubt (secure input, an unreadable field, or focus that left
/// the field, even between two checks) ends the watch. Nothing here is logged.
final class CorrectionWatcher {
    /// Seconds after the paste landed.
    static let checkpoints = [3.0, 7.0, 12.0]
    /// An edit must read the same twice, this far apart, so a half-typed word is not reported.
    static let stability = 1.2
    /// The baseline waits for the app to finish the paste, and stays off the paste's own path.
    static let settle = 0.25
    /// UTF-16 units read on either side of the pasted span.
    static let margin = 40
    /// Units right after the paste that must still follow it. The rest of `margin` leaves room for
    /// a correction that is longer than the pasted words.
    static let following = 20
    static let readTimeout: Float = 0.05

    /// The field right after the paste, without its text.
    private struct Baseline {
        /// Hash of the text before the paste within `margin`.
        var before: Int
        /// Hash of the text after the paste within `following`.
        var after: Int
        /// How many UTF-16 units followed the paste.
        var tail: Int
        /// A word stands next to the paste. Its hash agreeing later shows the field was not cleared.
        var anchored: Bool
    }
    private struct Watch {
        var request: CorrectionRequest
        var element: AXUIElement
        /// Where the pasted text starts, in UTF-16 units.
        var start: Int
        /// Nil for a paste at a caret.
        var replaced: ReplacedText?
        var baseline: Baseline?
        /// Keeps the focus notifications coming.
        var focus: AnyObject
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
    /// Hashes of the words the prepared paste replaces, once read.
    private var replacedWords: [Int]?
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

    /// Right after ⌘V was asked for, so the paste does not wait: notes the words of `selection`, to
    /// know them again after an undo. Reads nothing for a caret, and at most `margin` past the
    /// length of the paste. When the paste was faster, the words stay unknown.
    func noteReplaced(requestId: String, element: AXUIElement, selection: CFRange?) {
        guard let request = prepared, request.requestId == requestId, let selection, selection.length > 0 else { return }
        AXUIElementSetMessagingTimeout(element, Self.readTimeout)
        let length = min(selection.length, request.text.utf16.count + Self.margin)
        guard allowed(element, pid: request.pid),
              let text = probe.string(element, CFRange(location: selection.location, length: length)),
              allowed(element, pid: request.pid), let now = probe.selection(element),
              // Still selected after the read, so this was not the pasted text.
              now.location == selection.location, now.length == selection.length else { return }
        replacedWords = Self.words(text).map(\.hashed)
    }

    /// The paste landed in `element`, over `selection`. Observes the focus from here on; the first
    /// read is `settle` later.
    func arm(requestId: String, element: AXUIElement, selection: CFRange?) {
        guard let request = prepared, request.requestId == requestId else { return }
        let words = replacedWords
        prepared = nil
        replacedWords = nil
        guard let selection, selection.location >= 0, selection.length >= 0 else { return }
        let replaced = selection.length > 0 ? ReplacedText(length: selection.length, words: words) : nil
        let current = generation
        guard let focus = probe.observeFocus(request.pid, { [weak self] focused in
            guard let self, self.generation == current else { return }
            // Coming back to the field later does not undo leaving it.
            if let focused, CFEqual(focused, element) { return }
            self.cancel()
        }) else { return }
        active = Watch(request: request, element: element, start: selection.location, replaced: replaced, focus: focus)
        later(Self.settle) { [weak self] in self?.takeBaseline() }
        for time in Self.checkpoints {
            later(time) { [weak self] in self?.check(last: time == Self.checkpoints.last) }
        }
    }

    /// The paste did not land or was cancelled.
    func discard(requestId: String) {
        if prepared?.requestId == requestId { prepared = nil; replacedWords = nil }
    }

    /// A new recording or paste, or the setting turned off.
    func cancel() {
        generation += 1
        prepared = nil
        replacedWords = nil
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
        let after = Array(slice.text.dropFirst(pasted.count).prefix(Self.following))
        active?.baseline = Baseline(before: slice.before.hashValue, after: after.hashValue,
                                    tail: slice.count - watch.start - pasted.count,
                                    anchored: [slice.before, after].contains { !Self.words(String(decoding: $0, as: UTF16.self)).isEmpty })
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
        // The span ends where the text that followed the paste starts. Both its length and its first
        // units must agree, or existing text could pass for the pasted words after an undo. A span
        // that is gone or cannot be placed ends the watch: later text there is not a correction.
        let length = slice.count - baseline.tail - watch.start
        let following = min(baseline.tail, Self.following)
        guard length > 0, slice.text.count >= length + following,
              Array(slice.text[length..<(length + following)]).hashValue == baseline.after else { return .ended }
        let span = Array(slice.text[..<length])
        let pasted = String(decoding: Self.units(watch.request.text), as: UTF16.self), edited = String(decoding: span, as: UTF16.self)
        if let replaced = watch.replaced, edited != pasted {
            // Undone: exactly the selected text is back, or as far as is known.
            let now = Self.words(edited).map(\.hashed)
            if let words = replaced.words { if now == words, Self.words(pasted).map(\.hashed) != words { return .ended } }
            else if length == replaced.length { return .ended }
        }
        return Self.correction(pasted: pasted, edited: edited, anchored: baseline.anchored, replaced: watch.replaced)
            .map(Reading.corrected) ?? .unchanged
    }

    /// Asked before every read: the same app and the very same field, and nothing secret.
    private func allowed(_ element: AXUIElement, pid: pid_t) -> Bool {
        guard !probe.secureInput(), probe.frontmostPID() == pid,
              let focused = probe.focused(pid), CFEqual(focused, element) else { return false }
        return probe.isSecureField(element) == false
    }

    private func read(_ watch: Watch) -> Slice? {
        AXUIElementSetMessagingTimeout(watch.element, Self.readTimeout)
        guard allowed(watch.element, pid: watch.request.pid), let count = probe.length(watch.element) else { return nil }
        let lower = max(0, watch.start - Self.margin)
        let upper = min(count, watch.start + watch.request.text.utf16.count + Self.margin)
        // An empty rest means the text is gone, for example a message that was sent.
        guard upper > watch.start, allowed(watch.element, pid: watch.request.pid),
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

    /// The one place where the pasted span differs, when one or two words there were respelled and
    /// the rest of it, up to its last character, is untouched. Something must show that this is still
    /// the paste and not new text in a cleared field: an unchanged word of the paste, or a word next to
    /// it (`anchored`) and a closer likeness. Nor may it be the text an undo brings back (`replaced`).
    static func correction(pasted: String, edited: String, anchored: Bool, replaced: ReplacedText? = nil) -> Correction? {
        // All of the paste is still there: the user only typed at its edges.
        guard !edited.contains(pasted) else { return nil }
        let old = words(pasted), new = words(edited)
        guard let first = zip(old, new).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset,
              pasted[..<old[first].startIndex] == edited[..<new[first].startIndex] else { return nil }
        for (oldCount, newCount) in [(1, 1), (1, 2), (2, 1), (2, 2)] {
            guard first + oldCount <= old.count, first + newCount <= new.count else { continue }
            let from = old[first..<(first + oldCount)], to = new[first..<(first + newCount)]
            let was = pasted[from.first!.startIndex..<from.last!.endIndex]
            let now = edited[to.first!.startIndex..<to.last!.endIndex]
            guard pasted[was.endIndex...] == edited[now.endIndex...] else { continue }
            guard !was.contains(where: \.isNewline), !now.contains(where: \.isNewline),
                  // A number is no spelling, and may be private.
                  was.contains(where: \.isLetter), now.contains(where: \.isLetter),
                  // A lone word over an unknown selection could be that selection.
                  old.count > oldCount || (anchored && (replaced == nil || replaced?.words != nil)),
                  isRespelling(from, to, closely: old.count == oldCount),
                  replaced?.isBack(in: edited, words: new, changed: first..<(first + newCount)) != true else { return nil }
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
    /// one word alone fits as well, the other was added or removed next to it. `closely`: at least half
    /// of the letters agree.
    private static func isRespelling(_ old: ArraySlice<Substring>, _ new: ArraySlice<Substring>, closely: Bool) -> Bool {
        func related(_ a: String, _ b: String) -> Bool {
            let length = max(a.count, b.count), changes = distance(a, b)
            // Short words with nothing in common ("hi", "ok") are not alike.
            return changes < length && changes <= length / 2 + (closely ? 0 : 1)
        }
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
