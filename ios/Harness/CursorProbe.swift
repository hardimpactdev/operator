import SwiftUI
import UIKit

/// A real text view for the system's keyboards (launch argument -cursorProbe): Apple's keyboard
/// and the installed Operator keyboard extension both type into it, and the line below it says
/// where the cursor is. So the space bar trackpad of both can be measured with the same drags.
/// `-probeText <text>` sets the text (\n in it becomes a line break), `-probeCaret <index>` the
/// cursor's start, and `-probeSingleLine` makes it a one-line text field.
struct CursorProbeView: View {
    @State private var report = "sel=?"
    private static let args = ProcessInfo.processInfo.arguments
    private static var text: String {
        if let i = args.firstIndex(of: "-probeText"), i + 1 < args.count { return args[i + 1].replacingOccurrences(of: "\\n", with: "\n") }
        return "De eerste alinea is lang genoeg om over meerdere regels te lopen, zodat de cursor ook binnen een alinea omhoog en omlaag kan.\nKort.\nDe derde alinea heeft weer genoeg woorden voor twee of drie regels tekst op dit scherm, denk ik zo."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(report).font(.caption2.monospaced()).accessibilityIdentifier("probe")
                Spacer()
                // Closes the keyboard, so a test can open it again with a tap on the text.
                Button("Hide keyboard") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
                .font(.caption)
                .accessibilityIdentifier("probeHide")
            }
            ProbeText(text: Self.text, singleLine: Self.args.contains("-probeSingleLine"), report: $report)
                .frame(height: Self.args.contains("-probeSingleLine") ? 44 : 260)
                .border(Color.gray.opacity(0.4))
            Spacer()
        }
        .padding(16)
        .preferredColorScheme(Self.args.contains("-dark") ? .dark : .light)
    }
}

private struct ProbeText: UIViewRepresentable {
    let text: String
    let singleLine: Bool
    @Binding var report: String

    /// `-probeCaret <index>`: where the cursor starts (UTF-16); the end without it.
    static var caret: Int? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-probeCaret"), i + 1 < args.count else { return nil }
        return Int(args[i + 1])
    }

    func makeCoordinator() -> Coordinator { Coordinator(report: $report) }

    func makeUIView(context: Context) -> UIView {
        if singleLine {
            let field = UITextField()
            field.font = .systemFont(ofSize: 17)
            field.text = text
            let caret = ProbeText.caret
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if let caret, let position = field.position(from: field.beginningOfDocument, offset: caret) {
                    field.selectedTextRange = field.textRange(from: position, to: position)
                }
            }
            field.accessibilityIdentifier = "probeField"
            field.addTarget(context.coordinator, action: #selector(Coordinator.fieldChanged(_:)), for: .allEditingEvents)
            context.coordinator.field = field
            context.coordinator.startPolling()
            DispatchQueue.main.async { field.becomeFirstResponder() }
            return field
        }
        let view = UITextView()
        view.font = .systemFont(ofSize: 17)
        view.text = text
        view.delegate = context.coordinator
        view.accessibilityIdentifier = "probeField"
        let length = (text as NSString).length
        view.selectedRange = NSRange(location: min(length, ProbeText.caret ?? length), length: 0)
        DispatchQueue.main.async {
            view.becomeFirstResponder()
            context.coordinator.describe(view)
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}

    final class Coordinator: NSObject, UITextViewDelegate {
        @Binding var report: String
        weak var field: UITextField?
        private var timer: Timer?
        init(report: Binding<String>) { _report = report }

        func textViewDidChangeSelection(_ textView: UITextView) { describe(textView) }

        /// The cursor as a character index (UTF-16), its line (counted by the layout) and its x.
        func describe(_ view: UITextView) {
            guard let range = view.selectedTextRange else { return }
            let caret = view.caretRect(for: range.start)
            let line = Int((caret.midY - view.textContainerInset.top) / (view.font?.lineHeight ?? 20))
            let location = view.selectedRange.location
            let prefix = String((view.text as NSString).substring(to: location))
            let lineStart = prefix.lastIndex(of: "\n").map { prefix.distance(from: prefix.startIndex, to: $0) + 1 } ?? 0
            report = String(format: "sel=%d len=%d line=%d x=%.0f col=%d width=%.0f lineH=%.1f", location, view.selectedRange.length, line,
                            caret.minX, prefix.count - lineStart, view.bounds.width, view.font?.lineHeight ?? 0)
        }

        func startPolling() {
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self, let field = self.field, let range = field.selectedTextRange else { return }
                let location = field.offset(from: field.beginningOfDocument, to: range.start)
                let text = String(format: "sel=%d line=0 x=%.0f single", location, field.caretRect(for: range.start).minX)
                if text != self.report { self.report = text }
            }
        }

        @objc func fieldChanged(_ field: UITextField) {}
    }
}
