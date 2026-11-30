import CoreImage
import Vision

final class PersonMatte {
    private let request = VNGeneratePersonSegmentationRequest()
    private let handler = VNSequenceRequestHandler()

    init(quality: VNGeneratePersonSegmentationRequest.QualityLevel) {
        request.qualityLevel = quality
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    func mask(for image: CIImage, pixels: CVPixelBuffer? = nil) -> CIImage? {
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

        guard let pixels = request.results?.first?.pixelBuffer else { return nil }
        let mask = CIImage(cvPixelBuffer: pixels, options: [.colorSpace: NSNull()])
        let scaleX = extent.width / mask.extent.width
        let scaleY = extent.height / mask.extent.height
        let transform = CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY, tx: extent.minX, ty: extent.minY)
        return mask.clampedToExtent()
            .transformed(by: transform)
            .cropped(to: extent)
    }
}
