import Vision
import CoreGraphics
import CoreText
import Foundation

enum ScreenOCR {
    private static let queue = DispatchQueue(label: "product.screen-ocr", qos: .utility)
    private static var prepared = false // accessed only on queue

    static func warmUp() {
        queue.async {
            guard !prepared else { return }
            let context = CGContext(data: nil, width: 400, height: 80, bitsPerComponent: 8, bytesPerRow: 1600, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 400, height: 80))
            let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 24, nil), NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)]
            context.textPosition = CGPoint(x: 10, y: 25)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Prepare text recognition", attributes: attributes)), context)
            if let image = context.makeImage() { prepared = (try? recognize(image)) != nil }
        }
    }

    static func recognizeAsync(_ image: CGImage, isCurrent: @escaping () -> Bool) async throws -> [VNRecognizedTextObservation] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                // Old recordings must not consume OCR time after waiting in queue.
                guard isCurrent() else { continuation.resume(throwing: CancellationError()); return }
                do { continuation.resume(returning: try recognize(image)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    // ScreenCaptureKit can supply display-dependent pixel formats/color spaces.
    // Materialize owned, bounded SDR bytes so Vision never reads that surface.
    static func normalizedImage(_ image: CGImage) throws -> CGImage {
        let scale = min(1.0, 3000.0 / Double(max(image.width, image.height)))
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw NSError(domain: "Operator.ScreenOCR", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not allocate OCR image"])
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = context.makeImage() else {
            throw NSError(domain: "Operator.ScreenOCR", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not materialize OCR image"])
        }
        return result
    }

    static func recognize(_ image: CGImage) throws -> [VNRecognizedTextObservation] {
        let image = try normalizedImage(image)
        func perform(cpuOnly: Bool) throws -> [VNRecognizedTextObservation] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            if cpuOnly { request.usesCPUOnly = true }
            try VNImageRequestHandler(cgImage: image).perform([request])
            return request.results ?? []
        }
        do { return try perform(cpuOnly: false) }
        catch { return try perform(cpuOnly: true) }
    }
}
