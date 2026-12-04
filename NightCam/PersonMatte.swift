import CoreImage
import Vision

struct PersonMatteFrame {
    let image: CIImage
    let pixels: CVPixelBuffer

    func withSamples<Result>(_ read: (UnsafePointer<UInt8>, Int, Int, Int) -> Result) -> Result? {
        guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return nil }
        return read(UnsafePointer(base.assumingMemoryBound(to: UInt8.self)), CVPixelBufferGetWidth(pixels),
                    CVPixelBufferGetHeight(pixels), CVPixelBufferGetBytesPerRow(pixels))
    }

    /// The person's center of mass in image coordinates. Steadier than the bounds when an arm moves.
    var subjectCenter: CGPoint? {
        withSamples { base, width, height, stride -> CGPoint? in
            var sumX = 0, sumY = 0, count = 0
            for y in Swift.stride(from: 0, to: height, by: 4) {
                for x in Swift.stride(from: 0, to: width, by: 4) where base[y * stride + x] >= 170 {
                    sumX += x
                    sumY += y
                    count += 1
                }
            }
            guard count > 0 else { return nil }
            let extent = image.extent
            let x = (CGFloat(sumX) / CGFloat(count) + 0.5) * extent.width / CGFloat(width)
            let y = (CGFloat(sumY) / CGFloat(count) + 0.5) * extent.height / CGFloat(height)
            return CGPoint(x: extent.minX + x, y: extent.maxY - y)
        } ?? nil
    }

    var subjectBounds: CGRect? {
        withSamples { base, width, height, stride -> CGRect? in
            var left = width, right = -1, top = height, bottom = -1
            for y in Swift.stride(from: 0, to: height, by: 4) {
                for x in Swift.stride(from: 0, to: width, by: 4) where base[y * stride + x] >= 170 {
                    left = min(left, x)
                    right = max(right, x)
                    top = min(top, y)
                    bottom = max(bottom, y)
                }
            }
            guard right >= left, bottom >= top else { return nil }
            let extent = image.extent
            let xScale = extent.width / CGFloat(width)
            let yScale = extent.height / CGFloat(height)
            return CGRect(x: extent.minX + CGFloat(left) * xScale, y: extent.maxY - CGFloat(bottom + 1) * yScale,
                          width: CGFloat(right - left + 1) * xScale, height: CGFloat(bottom - top + 1) * yScale)
        } ?? nil
    }
}

final class PersonMatte {
    private let request = VNGeneratePersonSegmentationRequest()
    private let handler = VNSequenceRequestHandler()

    init(quality: VNGeneratePersonSegmentationRequest.QualityLevel) {
        request.qualityLevel = quality
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    func mask(for image: CIImage, pixels: CVPixelBuffer? = nil) -> PersonMatteFrame? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        do {
            if let pixels = pixels {
                try handler.perform([request], on: pixels, orientation: .up)
            } else {
                let scale = min(1, 1152 / max(extent.width, extent.height))
                let sample = image.transformed(by: CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                                                    tx: -extent.minX * scale, ty: -extent.minY * scale))
                try handler.perform([request], on: sample, orientation: .up)
            }
        } catch { return nil }

        guard let pixels = request.results?.first?.pixelBuffer,
              CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_OneComponent8 else { return nil }
        let mask = CIImage(cvPixelBuffer: pixels, options: [.colorSpace: NSNull()])
        let scaleX = extent.width / mask.extent.width
        let scaleY = extent.height / mask.extent.height
        let transform = CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY, tx: extent.minX, ty: extent.minY)
        let aligned = mask.clampedToExtent()
            .transformed(by: transform)
            .cropped(to: extent)
        return PersonMatteFrame(image: aligned, pixels: pixels)
    }
}
