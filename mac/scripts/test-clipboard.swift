import AppKit

/// Another process that owns a pasteboard item and makes its data only when read (as Office,
/// Figma and Universal Clipboard do); `slow` representations take `delay` seconds.
final class Provider: NSObject, NSPasteboardItemDataProvider {
    let delay: TimeInterval
    let slow: Set<NSPasteboard.PasteboardType>
    init(delay: TimeInterval, slow: Set<NSPasteboard.PasteboardType>) { self.delay = delay; self.slow = slow }
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if slow.contains(type) { Thread.sleep(forTimeInterval: delay) }
        item.setData(Data("lazy \(type.rawValue)".utf8), forType: type)
    }

    /// `provide <board> <delay> <slow types…>`: offers text and a private type, then serves reads.
    /// A delay of -1 writes them at once (an ordinary copy) with RTF in between.
    static func serve(_ arguments: [String]) -> Never {
        let board = NSPasteboard(name: .init(arguments[0]))
        let provider = Provider(delay: Double(arguments[1])!, slow: Set(arguments.dropFirst(2).map { .init($0) }))
        let item = NSPasteboardItem()
        if provider.delay < 0 {
            item.setString("rich", forType: .string)
            item.setData(Data("{\\rtf1 rich}".utf8), forType: .rtf)
            item.setData(Data([1, 2, 3]), forType: .init("com.example.private"))
        } else {
            item.setDataProvider(provider, forTypes: [.string, .init("com.example.private")])
        }
        board.clearContents()
        board.writeObjects([item])
        print("ready"); fflush(stdout)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 10))
        exit(0)
    }

    /// Starts a provider process and waits until it owns `board`.
    static func start(_ board: NSPasteboard, delay: TimeInterval, slow: [NSPasteboard.PasteboardType]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["provide", board.name.rawValue, String(delay)] + slow.map(\.rawValue)
        let out = Pipe()
        process.standardOutput = out
        try! process.run()
        _ = out.fileHandleForReading.availableData  // "ready"
        return process
    }
}

@main
struct ClipboardTests {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "provide" { Provider.serve(Array(CommandLine.arguments.dropFirst(2))) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var scheduled: [() -> Void] = []
        // A generous budget: these checks are about restoration, not timing (a loaded VM is slow).
        let clipboard = PasteClipboard(board: board, saveBudget: 2, schedule: { scheduled.append($0) })
        func set(_ text: String) { board.clearContents(); board.setString(text, forType: .string) }
        func check(_ text: String) { precondition(board.string(forType: .string) == text) }

        set("original")
        precondition(clipboard.prepare("skipped transcript", requestId: "skip"))
        clipboard.finish(requestId: "skip", dispatched: false)
        precondition(scheduled.isEmpty)
        check("skipped transcript")

        set("original")
        precondition(clipboard.prepare("failed transcript", requestId: "fail"))
        clipboard.finish(requestId: "fail", dispatched: false)
        precondition(scheduled.isEmpty)
        check("failed transcript")

        set("original")
        precondition(clipboard.prepare("successful transcript", requestId: "success"))
        clipboard.finish(requestId: "wrong", dispatched: true)
        precondition(scheduled.isEmpty)
        clipboard.finish(requestId: "success", dispatched: true)
        check("successful transcript")
        precondition(scheduled.count == 1)
        scheduled.removeFirst()()
        check("original")
        clipboard.finish(requestId: "success", dispatched: true)
        precondition(scheduled.isEmpty)

        // Seen landing: the clipboard comes back at once.
        set("original")
        precondition(clipboard.prepare("landed transcript", requestId: "landed"))
        clipboard.finish(requestId: "landed", dispatched: true, landed: true)
        precondition(scheduled.isEmpty)
        check("original")
        precondition(clipboard.prepare("next", requestId: "next"))
        clipboard.finish(requestId: "next", dispatched: true, landed: true)
        check("original")

        precondition(clipboard.prepare("transcript", requestId: "changed"))
        clipboard.finish(requestId: "changed", dispatched: true)
        set("user copied something else")
        scheduled.removeFirst()()
        check("user copied something else")

        precondition(clipboard.prepare("older", requestId: "older"))
        clipboard.finish(requestId: "older", dispatched: true)
        precondition(clipboard.prepare("newer fallback", requestId: "newer"))
        clipboard.finish(requestId: "newer", dispatched: false)
        scheduled.removeFirst()()
        check("newer fallback")
        set("before cancellation")
        precondition(clipboard.prepare("cancelled command", requestId: "cancel"))
        precondition(clipboard.isPending(requestId: "cancel"))
        clipboard.cancel(requestId: "wrong")
        precondition(clipboard.isPending(requestId: "cancel"))
        clipboard.cancel(requestId: "cancel")
        precondition(!clipboard.isPending(requestId: "cancel"))
        check("before cancellation")
        clipboard.finish(requestId: "cancel", dispatched: true)
        precondition(scheduled.isEmpty)
        precondition(clipboard.prepare("cancelled command", requestId: "changed-cancel"))
        set("new user clipboard")
        clipboard.cancel(requestId: "changed-cancel")
        check("new user clipboard")

        // A second paste before the first one's restoration: the original comes back, not the
        // first transcript.
        set("original")
        precondition(clipboard.prepare("first", requestId: "first"))
        clipboard.finish(requestId: "first", dispatched: true)
        precondition(clipboard.prepare("second", requestId: "second"))
        clipboard.finish(requestId: "second", dispatched: true)
        precondition(scheduled.count == 2)
        scheduled.removeFirst()()
        check("second")
        scheduled.removeFirst()()
        check("original")
        // The same while the first paste still waits for its result (Operator's paste check).
        set("original")
        precondition(clipboard.prepare("first", requestId: "first"))
        precondition(clipboard.prepare("second", requestId: "second"))
        clipboard.finish(requestId: "first", dispatched: true)
        precondition(scheduled.isEmpty)
        clipboard.finish(requestId: "second", dispatched: true)
        scheduled.removeFirst()()
        check("original")
        // Something else copied in between: that is what the second paste restores.
        precondition(clipboard.prepare("first", requestId: "first"))
        clipboard.finish(requestId: "first", dispatched: true)
        set("user copy")
        precondition(clipboard.prepare("second", requestId: "second"))
        clipboard.finish(requestId: "second", dispatched: true)
        scheduled.removeFirst()()
        check("second")
        scheduled.removeFirst()()
        check("user copy")

        // Another app's copy with several representations comes back whole and in its order.
        let owner = Provider.start(board, delay: -1, slow: [])
        let types = board.pasteboardItems!.first!.types
        precondition(clipboard.prepare("transcript", requestId: "rich"))
        clipboard.finish(requestId: "rich", dispatched: true, landed: true)
        precondition(board.pasteboardItems?.first?.types == types, "\(String(describing: board.pasteboardItems?.first?.types)) != \(types)")
        precondition(board.data(forType: .init("com.example.private")) == Data([1, 2, 3]))
        check("rich")
        owner.terminate()
        // The clipboard this process wrote back is reused, not read again.
        precondition(clipboard.prepare("again", requestId: "again"))
        clipboard.finish(requestId: "again", dispatched: true, landed: true)
        precondition(board.pasteboardItems?.first?.types == types)
        check("rich")

        // Promised data from another process: read at once when it is quick; a slow representation
        // never holds up the paste, and what was read in time comes back.
        var notes: [String] = []
        let timed = PasteClipboard(board: board, saveBudget: 0.1, schedule: { scheduled.append($0) })
        timed.report = { notes.append($0) }
        var provider = Provider.start(board, delay: 0, slow: [])
        let quick = PasteClipboard(board: board, saveBudget: 1, schedule: { scheduled.append($0) })
        precondition(quick.prepare("transcript", requestId: "quick"))
        quick.finish(requestId: "quick", dispatched: true, landed: true)
        check("lazy public.utf8-plain-text")
        precondition(board.data(forType: .init("com.example.private")) == Data("lazy com.example.private".utf8))
        provider.terminate()

        provider = Provider.start(board, delay: 2, slow: [.init("com.example.private")])
        var began = Date()
        precondition(timed.prepare("transcript", requestId: "slow"))
        let waited = Date().timeIntervalSince(began)
        // The provider takes 2 s; well under that proves the paste did not wait (a loaded VM wakes late).
        precondition(waited < 1, "the paste waited \(waited) s for a slow provider")
        precondition(notes.count == 1 && notes[0].contains("kept 1 of 2"), "\(notes)")
        check("transcript")
        timed.finish(requestId: "slow", dispatched: true, landed: true)
        check("lazy public.utf8-plain-text")
        precondition(board.data(forType: .init("com.example.private")) == nil)
        provider.terminate()

        // Nothing read in time: the transcript stays rather than an empty clipboard.
        provider = Provider.start(board, delay: 2, slow: [.string, .init("com.example.private")])
        began = Date()
        precondition(timed.prepare("transcript", requestId: "none"))
        precondition(Date().timeIntervalSince(began) < 1)
        timed.finish(requestId: "none", dispatched: true, landed: true)
        check("transcript")
        provider.terminate()
        print("Clipboard fallback, acknowledgement, restoration, replacement and slow-provider checks passed.")
    }
}
