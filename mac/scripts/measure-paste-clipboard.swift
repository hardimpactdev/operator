import AppKit

// How long PasteClipboard.prepare (the work before ⌘V) takes for different clipboards, each
// owned by another process as in real use. Uses only the API every version has, so the same
// file measures an older PasteClipboard.swift too:
//   swiftc native/Sources/OperatorNative/PasteClipboard.swift scripts/measure-paste-clipboard.swift -o build/measure
//   build/measure

/// `own <board> <kind>`: puts one kind of clipboard on `board` and serves reads for 30 s.
final class Owner: NSObject, NSPasteboardItemDataProvider {
    static let big = 48 << 20
    let kind: String
    init(kind: String) { self.kind = kind }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        switch (kind, type) {
        case ("lazy-slow", .tiff), ("lazy-slow", .pdf): Thread.sleep(forTimeInterval: 1.0)  // an app rendering a copy
        case ("lazy-large", .tiff): item.setData(Data(count: Owner.big), forType: type); return
        default: break
        }
        item.setData(Data("lazy \(type.rawValue)".utf8), forType: type)
    }

    static func serve(_ name: String, _ kind: String) -> Never {
        let board = NSPasteboard(name: .init(name))
        let owner = Owner(kind: kind)
        let item = NSPasteboardItem()
        switch kind {
        case "text":
            item.setString("An ordinary copied sentence.", forType: .string)
        case "rich":
            item.setString("Rich text", forType: .string)
            item.setData(Data("{\\rtf1 Rich text}".utf8), forType: .rtf)
            item.setData(Data("<b>Rich text</b>".utf8), forType: .html)
        case "large":
            item.setString("A large image", forType: .string)
            item.setData(Data(count: big), forType: .tiff)
        default:  // lazy-slow, lazy-large: promised, made when read
            item.setDataProvider(owner, forTypes: [.string, .rtf, .tiff, .pdf])
        }
        board.clearContents()
        board.writeObjects([item])
        print("ready"); fflush(stdout)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 30))
        exit(0)
    }
}

@main
struct Measure {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.count == 4, arguments[1] == "own" { Owner.serve(arguments[2], arguments[3]) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for kind in ["text", "rich", "large", "lazy-slow", "lazy-large"] {
            var times: [Double] = []
            var restored = ""
            for round in 0..<5 {
                let owner = Process()
                owner.executableURL = URL(fileURLWithPath: arguments[0])
                owner.arguments = ["own", board.name.rawValue, kind]
                let out = Pipe()
                owner.standardOutput = out
                try! owner.run()
                _ = out.fileHandleForReading.availableData
                let clipboard = PasteClipboard(board: board, schedule: { _ in })
                let began = DispatchTime.now().uptimeNanoseconds
                _ = clipboard.prepare("transcript \(round)", requestId: "\(kind)-\(round)")
                times.append(Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6)
                clipboard.finish(requestId: "\(kind)-\(round)", dispatched: true, landed: true)
                restored = (board.pasteboardItems?.first?.types ?? []).map { $0.rawValue.components(separatedBy: ".").last! }.joined(separator: ",")
                owner.terminate()
                owner.waitUntilExit()
            }
            times.sort()
            print(String(format: "%-11@ prepare median %8.1f ms  max %8.1f ms  restored: %@", kind as NSString, times[2], times[4], restored))
        }
    }
}
