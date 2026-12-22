// Capture complete compositor frames from the live panel once Screen Recording is available.
// Compile with: swiftc -O -parse-as-library scripts/profile-panel-frames.swift -o /tmp/panel-frames
// Run: /tmp/panel-frames <pid> <output.json> <seconds>
// Correlate uptime with PanelTabSwitch / the timed demo log. Exclude idle gaps between switches;
// identical hashes are repeated captures, not new animation frames. Capture cadence is bounded
// by the VM display and ScreenCaptureKit, so also inspect the live animation and Instruments.
// This reads only the requested visible panel. It requests no permissions and changes no data.
import AppKit
import ScreenCaptureKit
import CoreMedia
import CoreVideo

final class FrameSink: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "panel.capture.frames")
    var frames: [[String: Any]] = []
    var streamError: String?
    let timeScale: Double
    override init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        timeScale = Double(info.numer) / Double(info.denom) / 1e9
        super.init()
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { self.streamError = error.localizedDescription }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let status = info[.status] as? Int,
              status == SCFrameStatus.complete.rawValue,
              let displayTime = info[.displayTime] as? UInt64,
              let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let raw = CVPixelBufferGetBaseAddress(pixels) else { return }
        let data = raw.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        let width = CVPixelBufferGetWidth(pixels)
        // A sparse fingerprint distinguishes real content updates from repeated frames.
        var hash: UInt64 = 14695981039346656037
        for y in Swift.stride(from: 0, to: height, by: 4) {
            for x in Swift.stride(from: 0, to: width * 4, by: 16) {
                for channel in 0..<3 { hash = (hash ^ UInt64(data[y * stride + x + channel])) &* 1099511628211 }
            }
        }
        frames.append(["uptime": Double(displayTime) * timeScale,
                       "pts": CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer)),
                       "hash": String(hash)])
    }
}

@main @MainActor struct CapturePanelFrames {
    static func main() async {
        do { try await capture() }
        catch { fputs("Frame capture failed: \(error)\n", stderr); exit(1) }
    }

    static func capture() async throws {
        // ScreenCaptureKit's window stream needs a WindowServer connection in a CLI host.
        _ = NSApplication.shared
        guard CGPreflightScreenCaptureAccess() else {
            fputs("Screen Recording access is not yet available\n", stderr); exit(2)
        }
        guard CommandLine.arguments.count == 4, let pid = Int32(CommandLine.arguments[1]),
              let seconds = Double(CommandLine.arguments[3]) else {
            fputs("usage: panel-frames <pid> <output.json> <seconds>\n", stderr); exit(2)
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.owningApplication?.processID == pid && $0.title == "Operator transcriptions" }) else {
            fputs("The requested panel is not visible\n", stderr); exit(3)
        }
        let configuration = SCStreamConfiguration()
        configuration.width = Int(window.frame.width * 2)
        configuration.height = Int(window.frame.height * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        configuration.queueDepth = 5
        configuration.showsCursor = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        let sink = FrameSink()
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration, delegate: sink)
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
        try await stream.startCapture()
        try await Task.sleep(for: .seconds(seconds))
        do { try await stream.stopCapture() }
        catch { sink.queue.sync { sink.streamError = error.localizedDescription } }
        let frames = sink.queue.sync { sink.frames }
        let streamError = sink.queue.sync { sink.streamError }
        var result: [String: Any] = ["pid": pid, "width": configuration.width, "height": configuration.height, "frames": frames]
        if let streamError { result["stream_error"] = streamError }
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
        if let streamError { fputs("Incomplete capture: \(streamError)\n", stderr); exit(3) }
        print("Captured \(frames.count) complete compositor frames")
    }
}
