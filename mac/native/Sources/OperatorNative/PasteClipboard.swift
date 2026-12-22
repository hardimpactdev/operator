import AppKit

// Own clipboard restoration until the main app confirms paste-key dispatch.
final class PasteClipboard {
    /// Per item, its representations in the owner's order.
    private typealias Items = [[(type: NSPasteboard.PasteboardType, data: Data)]]
    /// How long a paste waits to save the clipboard it replaces. Ordinary contents (text, a
    /// screenshot, files) read in a few milliseconds and come back whole. Data an app promised
    /// and makes only when read (Office, Figma, large images, Universal Clipboard from an iPhone)
    /// can take seconds: the paste does not wait for it, and only what was read in time comes
    /// back, text first.
    static let saveBudget: TimeInterval = 0.1
    /// Read first, so a clipboard that runs out of time still restores its text.
    private static let textTypes: [NSPasteboard.PasteboardType] = [.string, .rtf, .html, .URL, .fileURL, .rtfd]

    /// One paste: the clipboard it replaced (nil: nothing was read in time, so the transcript
    /// stays) and the change count after the transcript was copied.
    private final class Job {
        let id: String
        let saved: Items?
        let count: Int
        var done = false
        init(id: String, saved: Items?, count: Int) { self.id = id; self.saved = saved; self.count = count }
    }
    private let board: NSPasteboard
    private let schedule: (@escaping () -> Void) -> Void
    private let budget: TimeInterval
    /// What a save that ran out of time left out.
    var report: ((String) -> Void)?
    /// Copied, waiting for the paste result.
    private var pending: Job?
    /// Dispatched; its restoration has not run yet.
    private var scheduled: Job?
    /// The clipboard this process last wrote back and its change count. While it is still there
    /// it is reused instead of read: AppKit serves this process's own items on the reading thread,
    /// which it warns against off the main thread.
    private var written: (count: Int, items: Items)?

    init(board: NSPasteboard = .general,
         saveBudget: TimeInterval = PasteClipboard.saveBudget,
         schedule: @escaping (@escaping () -> Void) -> Void = { work in
             DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
         }) {
        self.board = board
        self.budget = saveBudget
        self.schedule = schedule
    }

    func prepare(_ text: String, requestId: String) -> Bool {
        // A paste soon after the last one finds that transcript still on the clipboard. The
        // clipboard to restore is then the one the last paste replaced, not its transcript.
        let previous = [pending, scheduled].compactMap { $0 }.first { !$0.done && board.changeCount == $0.count }
        previous?.done = true
        pending = nil
        scheduled = nil
        let saved = previous?.saved ?? save()
        board.clearContents()
        guard board.setString(text, forType: .string) else {
            // Do not leave the clipboard empty.
            if let saved { write(saved) }
            return false
        }
        pending = Job(id: requestId, saved: saved, count: board.changeCount)
        return true
    }

    /// Reads the clipboard on another thread for at most `budget`: a slow provider holds up that
    /// thread, never the paste. Representations read in time are kept; nil when none were.
    private func save() -> Items? {
        if let written, written.count == board.changeCount { return written.items }
        let items = board.pasteboardItems ?? []
        guard !items.isEmpty else { return [] }
        let reader = Reader(items.map { item in (item, item.types) })
        let finished = DispatchSemaphore(value: 0)
        let started = DispatchTime.now()
        DispatchQueue.global(qos: .userInteractive).async {
            reader.run()
            finished.signal()
        }
        let complete = finished.wait(timeout: started + budget) == .success
        let saved = reader.stop()
        if !complete {
            let types = items.map(\.types.count).reduce(0, +)
            let kept = saved.map(\.count).reduce(0, +)
            report?("clipboard save ran out of \(Int(budget * 1000)) ms: kept \(kept) of \(types) representations (\(reader.slow ?? "?") was still loading)")
            if saved.isEmpty { return nil }
        }
        return saved
    }

    /// Reads representations until stopped. Only what it read before `stop` counts.
    private final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private let items: [(item: NSPasteboardItem, types: [NSPasteboard.PasteboardType])]
        private var read: [[NSPasteboard.PasteboardType: Data]]
        private var stopped = false
        /// The representation being read when the time ran out.
        private(set) var slow: String?

        init(_ items: [(item: NSPasteboardItem, types: [NSPasteboard.PasteboardType])]) {
            self.items = items
            read = Array(repeating: [:], count: items.count)
        }

        func run() {
            // Text first in every item, then the rest in the owner's order.
            var order: [(Int, NSPasteboard.PasteboardType)] = []
            for (index, entry) in items.enumerated() {
                order += entry.types.filter { PasteClipboard.textTypes.contains($0) }.map { (index, $0) }
            }
            for (index, entry) in items.enumerated() {
                order += entry.types.filter { !PasteClipboard.textTypes.contains($0) }.map { (index, $0) }
            }
            for (index, type) in order {
                lock.lock()
                if stopped { lock.unlock(); return }
                slow = type.rawValue
                lock.unlock()
                let data = items[index].item.data(forType: type)
                lock.lock()
                if stopped { lock.unlock(); return }
                read[index][type] = data
                lock.unlock()
            }
        }

        /// What was read, per item in the owner's order; items with nothing read are left out.
        func stop() -> Items {
            lock.lock()
            defer { lock.unlock() }
            stopped = true
            return zip(items, read).compactMap { entry, values in
                let kept = entry.types.compactMap { type in values[type].map { (type, $0) } }
                return kept.isEmpty ? nil : kept
            }
        }
    }

    func isPending(requestId: String) -> Bool { pending?.id == requestId }

    func cancel(requestId: String) {
        guard let job = pending, job.id == requestId else { return }
        pending = nil
        restore(job)
    }

    /// `landed`: the focused text changed, so the app has read the clipboard and it comes back at
    /// once. Otherwise (a view whose text cannot be read) the app gets 1.2 s to read it.
    func finish(requestId: String, dispatched: Bool, landed: Bool = false) {
        guard let job = pending, job.id == requestId else { return }
        pending = nil
        // A skipped/failed paste leaves the transcript available for manual paste.
        guard dispatched else { return }
        if landed { restore(job); return }
        scheduled = job
        schedule { [self] in restore(job) }
    }

    /// Only while nothing else changed the clipboard since the transcript was copied.
    private func restore(_ job: Job) {
        guard !job.done, board.changeCount == job.count else { return }
        job.done = true
        if scheduled === job { scheduled = nil }
        if let saved = job.saved { write(saved) }
    }

    private func write(_ saved: Items) {
        let items = saved.map { values -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in values { item.setData(data, forType: type) }
            return item
        }
        board.clearContents()
        if !items.isEmpty { board.writeObjects(items) }
        written = (board.changeCount, saved)
    }
}
