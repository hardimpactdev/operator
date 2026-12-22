import Foundation
import CoreGraphics
import CoreText
import Vision

@main struct ScreenOCRTest {
    static func main() throws {
        let context = CGContext(data: nil, width: 1100, height: 200, bitsPerComponent: 8, bytesPerRow: 4400, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 1100, height: 200))
        let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 32, nil), NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)]
        for (line, y) in [("idempotency Kubernetes PostgreSQL", 110), ("The worker uses an idempotency key.", 40)] {
            context.textPosition = CGPoint(x: 30, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: attributes)), context)
        }
        let image = context.makeImage()!
        let normalized = try ScreenOCR.normalizedImage(image)
        precondition(normalized.bitsPerComponent == 8 && normalized.bitsPerPixel == 32)
        precondition(normalized.colorSpace?.name == CGColorSpace.sRGB)
        let gray = CGContext(data: nil, width: 4000, height: 100, bitsPerComponent: 8, bytesPerRow: 4000, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        let converted = try ScreenOCR.normalizedImage(gray.makeImage()!)
        precondition(converted.width == 3000 && converted.bitsPerPixel == 32)

        DispatchQueue.global().async {
            do {
                let started = Date()
                let text = try ScreenOCR.recognize(image).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                for word in ["idempotency", "Kubernetes", "PostgreSQL"] { precondition(text.contains(word), "Missing \(word): \(text)") }
                print("First OCR seconds: \(Date().timeIntervalSince(started))")
                let repeatStart = Date()
                _ = try ScreenOCR.recognize(image)
                print("Second OCR seconds: \(Date().timeIntervalSince(repeatStart))")
                print("Local Vision OCR recovered all three technical terms from the test image.")
                exit(0)
            } catch { print(error); exit(1) }
        }
        RunLoop.main.run()
    }
}
