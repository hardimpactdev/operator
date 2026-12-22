// Measures white bars in a fixed region of every frame of a screen recording.
// Usage: swift measure-bars.swift <video.mov> <x> <y> <w> <h> [threshold] > bars.jsonl
// Region in video pixels. Each output line: {"t": seconds, "bars": [[centerX, heightPx], ...]}
// A bar is a run of adjacent columns with at least two bright pixels; its height is the
// tallest column of bright pixels in the run.
import AVFoundation
import CoreVideo
import Foundation

let args = CommandLine.arguments
guard args.count >= 6, let x0 = Int(args[2]), let y0 = Int(args[3]), let w = Int(args[4]), let h = Int(args[5]) else {
    FileHandle.standardError.write("usage: measure-bars <video> x y w h [threshold]\n".data(using: .utf8)!)
    exit(2)
}
let threshold = args.count > 6 ? Int(args[6])! : 150
let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]))
let semaphore = DispatchSemaphore(value: 0)
var track: AVAssetTrack?
Task {
    track = try? await asset.loadTracks(withMediaType: .video).first
    semaphore.signal()
}
semaphore.wait()
guard let track else { FileHandle.standardError.write("no video track\n".data(using: .utf8)!); exit(1) }
let reader = try AVAssetReader(asset: asset)
let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
])
output.alwaysCopiesSampleData = false
reader.add(output)
reader.startReading()
var lines = 0
while let sample = output.copyNextSampleBuffer() {
    guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
    let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    let row = CVPixelBufferGetBytesPerRow(buffer)
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    var columns = [Int](repeating: 0, count: w)
    for x in 0..<w where x0 + x < width {
        var count = 0
        for y in 0..<h where y0 + y < height {
            let p = base + (y0 + y) * row + (x0 + x) * 4
            let lum = (Int(p[2]) * 299 + Int(p[1]) * 587 + Int(p[0]) * 114) / 1000
            if lum > threshold { count += 1 }
        }
        columns[x] = count
    }
    CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
    var bars: [[Int]] = []
    var start: Int?
    var tallest = 0
    for x in 0...w {
        let c = x < w ? columns[x] : 0
        if c >= 2 {
            if start == nil { start = x; tallest = 0 }
            tallest = max(tallest, c)
        } else if let s = start {
            bars.append([x0 + (s + x - 1) / 2, tallest])
            start = nil
        }
    }
    let json = try JSONSerialization.data(withJSONObject: ["t": t, "bars": bars, "size": [width, height]])
    FileHandle.standardOutput.write(json)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
    lines += 1
}
FileHandle.standardError.write("frames \(lines) status \(reader.status.rawValue) \(reader.error?.localizedDescription ?? "")\n".data(using: .utf8)!)
