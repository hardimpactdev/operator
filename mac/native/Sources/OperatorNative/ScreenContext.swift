import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision
import CoreVideo
import Synchronization

// Text lives on the main queue. The generation check is safe on the OCR queue. No images or context are saved.
final class ScreenContext: @unchecked Sendable {
    private let generation = Mutex(UUID())
    private func isCurrent(_ token: UUID) -> Bool { generation.withLock { $0 == token } }
    private var text = ""
    private var source = "Not ready before recording stopped"
    func reset() { generation.withLock { $0 = UUID() }; text = ""; source = "Not ready before recording stopped" }
    func take() -> (String, String) { let result = (text, source); reset(); return result }
    func snapshot() -> (String, String) { (text, source) }
    /// Called on the main queue when OCR text for the current recording is ready.
    var onText: ((String, String) -> Void)?
    func start(pid: pid_t) {
        reset()
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier != ProductIdentity.bundleID, app.bundleIdentifier != (ProductIdentity.bundleID + ".dev") else { return }
        let token = generation.withLock { $0 }
        func unavailable(_ reason: String) { DispatchQueue.main.async { if self.isCurrent(token) { self.source = reason } } }
        DispatchQueue.global(qos: .utility).async {
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 0.05)
            func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
                var result: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
                return result
            }
            // Fail closed if we cannot identify the focused field or its role.
            guard let focus = attribute(application, kAXFocusedUIElementAttribute),
                  CFGetTypeID(focus) == AXUIElementGetTypeID() else { unavailable("Focused field unavailable"); return }
            let element = focus as! AXUIElement
            guard attribute(element, kAXRoleAttribute) != nil,
                  attribute(element, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole else { unavailable("Secure or unidentified field skipped"); return }
            guard let value = attribute(application, kAXFocusedWindowAttribute),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { unavailable("Focused window unavailable"); return }
            let window = value as! AXUIElement
            let windowTitle = attribute(window, kAXTitleAttribute) as? String
            func bounds(_ item: AXUIElement) -> CGRect? {
                guard let p = attribute(item, kAXPositionAttribute), let z = attribute(item, kAXSizeAttribute),
                      CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(z) == AXValueGetTypeID() else { return nil }
                var point = CGPoint.zero; var size = CGSize.zero
                guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(z as! AXValue, .cgSize, &size) else { return nil }
                return CGRect(origin: point, size: size)
            }
            let windowFrame = bounds(window)
            let fieldFrame = bounds(element)
            func caret() -> CGRect? {
                guard let range = attribute(element, kAXSelectedTextRangeAttribute) else { return nil }
                var result: CFTypeRef?
                guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &result) == .success,
                      let value = result, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
                var rect = CGRect.zero
                guard AXValueGetValue(value as! AXValue, .cgRect, &rect), rect.height > 0 else { return nil }
                return rect
            }
            func pointer() -> CGRect? {
                guard let location = CGEvent(source: nil)?.location, windowFrame?.contains(location) == true else { return nil }
                return CGRect(origin: location, size: .zero)
            }
            // Web views, editors and terminals often report a field as large as the
            // window; then the caret, or else the pointer, marks the dictation spot.
            let fieldIsPrecise = fieldFrame.map { field in
                windowFrame.map { field.width * field.height < 0.5 * $0.width * $0.height } ?? true
            } ?? false
            let anchor: (String, CGRect)
            if fieldIsPrecise, let field = fieldFrame { anchor = ("field", field) }
            else if let rect = caret() { anchor = ("caret", rect) }
            else if let rect = pointer() { anchor = ("pointer", rect) }
            else { anchor = ("window", fieldFrame ?? windowFrame ?? .zero) }
            let focusFrame = anchor.1
            func distance(_ frame: CGRect) -> CGFloat {
                // Prefer text in the focused column; adjacent sidebars rank lower.
                let dx = max(0, max(focusFrame.minX - frame.maxX, frame.minX - focusFrame.maxX))
                let dy = max(0, max(focusFrame.minY - frame.maxY, frame.minY - focusFrame.maxY))
                return dx * 3 + dy
            }
            // Screenshot-only mode: no AX text can silently fill the prompt.
            guard CGPreflightScreenCaptureAccess() else { unavailable("Screen Recording permission required"); return }
            Task {
                var stage = "Window capture"
                do {
                    guard self.isCurrent(token) else { return }
                    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                    guard await MainActor.run(body: { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }) else { unavailable("Focused app changed before capture"); return }
                    let windows = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
                    guard let index = ScreenWindowMatch.index(in: windows.map { ScreenWindowCandidate(title: $0.title, frame: $0.frame) }, title: windowTitle, frame: windowFrame) else { unavailable("Focused window could not be matched for capture"); return }
                    let target = windows[index]
                    let filter = SCContentFilter(desktopIndependentWindow: target)
                    let config = SCStreamConfiguration()
                    config.width = min(3000, Int(target.frame.width * 2))
                    config.height = max(1, Int(Double(config.width) * target.frame.height / max(1, target.frame.width)))
                    config.showsCursor = false
                    config.pixelFormat = kCVPixelFormatType_32BGRA
                    guard self.isCurrent(token) else { return }
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    stage = "Text recognition"
                    unavailable("OCR still running when recording stopped")
                    let observations = try await ScreenOCR.recognizeAsync(image) {
                        self.isCurrent(token)
                    }
                    let ordered = observations.sorted { a, b in
                        func score(_ observation: VNRecognizedTextObservation) -> CGFloat {
                            let box = observation.boundingBox
                            let frame = CGRect(x: target.frame.minX + box.minX * target.frame.width,
                                               y: target.frame.minY + (1 - box.maxY) * target.frame.height,
                                               width: box.width * target.frame.width, height: box.height * target.frame.height)
                            return distance(frame)
                        }
                        return score(a) < score(b)
                    }
                    let text = String(ordered.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n").prefix(8000))
                    DispatchQueue.main.async {
                        guard self.isCurrent(token) else { return }
                        self.text = text; self.source = text.isEmpty ? "Screenshot OCR found no text" : "Screenshot OCR, nearest to \(anchor.0)"
                        if !text.isEmpty { self.onText?(self.text, self.source) }
                    }
                } catch is CancellationError { return }
                catch {
                    let error = error as NSError
                    unavailable("\(stage) failed: \(error.domain) \(error.code) — \(error.localizedDescription)")
                }
            }
        }
    }
}
