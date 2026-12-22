// Stacks crops of a screen recording into one PNG, for looking at motion frame by frame.
// Usage: swift filmstrip.swift <video> <out.png> <x> <y> <w> <h> <start> <end> <step>
// Region in video pixels, times in seconds of the video. Each row is the newest frame at or
// before its time, labelled on the left by a dark band whose width encodes nothing.
import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

let a = CommandLine.arguments
guard a.count >= 10, let x = Int(a[3]), let y = Int(a[4]), let w = Int(a[5]), let h = Int(a[6]),
      let start = Double(a[7]), let end = Double(a[8]), let step = Double(a[9]) else {
    FileHandle.standardError.write("usage: filmstrip video out x y w h start end step\n".data(using: .utf8)!); exit(2)
}
let asset = AVURLAsset(url: URL(fileURLWithPath: a[1]))
let sem = DispatchSemaphore(value: 0)
var track: AVAssetTrack?
Task { track = try? await asset.loadTracks(withMediaType: .video).first; sem.signal() }
sem.wait()
let reader = try AVAssetReader(asset: asset)
let output = AVAssetReaderTrackOutput(track: track!, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
reader.add(output)
reader.startReading()
var times: [Double] = []
var t = start
while t <= end + 1e-9 { times.append(t); t += step }
let gap = 4
let ctx = CGContext(data: nil, width: w, height: times.count * (h + gap), bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
ctx.setFillColor(CGColor(red: 1, green: 0, blue: 1, alpha: 1))
ctx.fill(CGRect(x: 0, y: 0, width: w, height: times.count * (h + gap)))
var index = 0
var last: CGImage?
func crop(_ buffer: CVPixelBuffer) -> CGImage? {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddress(buffer)!
    let row = CVPixelBufferGetBytesPerRow(buffer)
    let full = CGContext(data: base, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer), bitsPerComponent: 8,
                         bytesPerRow: row, space: CGColorSpaceCreateDeviceRGB(),
                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    return full.makeImage()?.cropping(to: CGRect(x: x, y: y, width: w, height: h))
}
func draw(_ image: CGImage, row: Int) {
    let top = times.count * (h + gap) - (row + 1) * (h + gap)
    ctx.draw(image, in: CGRect(x: 0, y: top + gap, width: w, height: h))
}
while let sample = output.copyNextSampleBuffer(), index < times.count {
    let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
    guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
    while index < times.count, pts > times[index] {
        if let last { draw(last, row: index) }
        index += 1
    }
    last = crop(buffer)
}
while index < times.count { if let last { draw(last, row: index) }; index += 1 }
let image = ctx.makeImage()!
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[2]) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, image, nil)
CGImageDestinationFinalize(dest)
