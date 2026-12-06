import CoreImage
import Vision

/// Clear skin and body hair. They're applied to the camera picture before the filter, so they work under
/// every look, and clones and saved photos and videos get them too.
struct RetouchSettings: Equatable {
    /// Evens out redness and clears small red spots such as acne.
    var clearSkin = 0.0
    /// Fades fine dark body hair. All the way removes it.
    var bodyHair = 0.0

    var isOn: Bool { clearSkin > 0 || bodyHair > 0 }
}

enum Retouch {
    private static let detailKernel = makeKernel("retouchHairDetail")
    private static let hairKernel = makeKernel("retouchHair")
    private static let skinKernel = makeKernel("retouchSkin")

    static var isAvailable: Bool { detailKernel != nil && hairKernel != nil && skinKernel != nil }

    /// `faces` are in the image's coordinates. Heads are left alone, so eyebrows, beards and lips stay.
    static func apply(_ settings: RetouchSettings, to image: CIImage, matte: PersonMatteFrame?,
                      faces: [CGRect]) -> CIImage {
        let extent = image.extent
        guard settings.isOn, isAvailable, extent.width > 1, extent.height > 1 else { return image }
        // Only the area around you is worked on, which keeps 4K quick.
        var region = extent
        if let matte = matte {
            guard let bounds = matte.subjectBounds else { return image }
            let pad = max(bounds.width, bounds.height) * 0.04 + 8
            region = bounds.insetBy(dx: -pad, dy: -pad).integral.intersection(extent)
            guard region.width > 1, region.height > 1 else { return image }
        }
        // Sizes are set for 1080p and scale with the picture.
        let scale = min(extent.width, extent.height) / 1080
        let body = matte?.image ?? CIImage(color: .white).cropped(to: extent)
        let heads = headVectors(faces)
        var result = image.cropped(to: region)
        if settings.bodyHair > 0,
           let smooth = removeHair(result, body: body, heads: heads, amount: settings.bodyHair, scale: scale) {
            result = smooth
        }
        if settings.clearSkin > 0,
           let clear = clearSkin(result, body: body, heads: heads, amount: settings.clearSkin, scale: scale) {
            result = clear
        }
        return result.cropped(to: region).composited(over: image)
    }

    /// For a saved photo: finds you and your face in the full picture first.
    static func applyToStill(_ settings: RetouchSettings, to image: CIImage) -> CIImage {
        guard settings.isOn, isAvailable else { return image }
        let matte = PersonMatte(quality: .accurate).mask(for: image)
        return apply(settings, to: image, matte: matte, faces: FaceFinder.faces(in: image))
    }

    private static func removeHair(_ image: CIImage, body: CIImage, heads: [CIVector], amount: Double,
                                   scale: CGFloat) -> CIImage? {
        guard let detailKernel = detailKernel, let hairKernel = hairKernel else { return nil }
        let extent = image.extent
        let clamped = image.clampedToExtent()
        // A small closing fills only hair-thin dark lines; where there are many, it's hair. A wider one fills
        // tangles of hair, and is used where the fine lines show it's hair, not a muscle line.
        let thin = closing(clamped, radius: max(1, Int((1.2 * scale).rounded())))
        let wide = closing(clamped, radius: max(2, Int((3 * scale).rounded())))
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.0 * scale])
            .cropped(to: extent)
        guard let detail = detailKernel.apply(extent: extent, arguments: [image, thin]) else { return nil }
        let texture = detail.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 3 * scale])
            .cropped(to: extent)
        return hairKernel.apply(extent: extent, arguments: [image, wide, texture, body, heads[0], heads[1], amount])
    }

    private static func clearSkin(_ image: CIImage, body: CIImage, heads: [CIVector], amount: Double,
                                  scale: CGFloat) -> CIImage? {
        guard let skinKernel = skinKernel else { return nil }
        let extent = image.extent
        let clamped = image.clampedToExtent()
        let blurred = { (radius: CGFloat) in
            clamped.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius * scale]).cropped(to: extent)
        }
        return skinKernel.apply(extent: extent, arguments: [image, blurred(0.8), blurred(4), blurred(10), body,
                                                            heads[0], heads[1], amount])
    }

    private static func closing(_ image: CIImage, radius: Int) -> CIImage {
        let size = 2 * radius + 1
        let parameters: [String: Any] = ["inputWidth": size, "inputHeight": size]
        return image.applyingFilter("CIMorphologyRectangleMaximum", parameters: parameters)
            .applyingFilter("CIMorphologyRectangleMinimum", parameters: parameters)
    }

    /// The two largest faces as head ellipses: wider than the face, up over the hairline and down to the beard.
    private static func headVectors(_ faces: [CGRect]) -> [CIVector] {
        let largest = faces.sorted { $0.width * $0.height > $1.width * $1.height }.prefix(2)
        var vectors = largest.map { face in
            CIVector(x: face.midX, y: face.midY + face.height * 0.15, z: face.width * 0.8, w: face.height * 0.85)
        }
        while vectors.count < 2 { vectors.append(CIVector(x: 0, y: 0, z: 0, w: 0)) }
        return vectors
    }

    private static func makeKernel(_ name: String) -> CIColorKernel? {
        guard let library = ImageKernels.library else { return nil }
        return try? CIColorKernel(functionName: name, fromMetalLibraryData: library)
    }
}

/// Finds faces a few times a second while retouching, so the head can be left alone. The search runs on
/// its own queue so the camera never waits for it.
final class FaceFinder {
    private let work = DispatchQueue(label: "NightCam.faces", qos: .userInitiated)
    private let lock = NSLock()
    /// Normalized, lower-left origin like Core Image.
    private var found = [CGRect]()
    private var searching = false
    private var lastSearch = -Double.infinity
    private var lastSeen = -Double.infinity
    private var generation = 0

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        found = []
        lastSearch = -.infinity
        lastSeen = -.infinity
        generation += 1
    }

    /// The faces last found, placed in an image covering `extent`. Starts a new search at most five times a
    /// second, and keeps the last faces for a moment when one is missed.
    func faces(in pixels: CVPixelBuffer, extent: CGRect, at time: Double) -> [CGRect] {
        lock.lock()
        let current = found
        let starts = !searching && time - lastSearch >= 0.2
        if starts {
            searching = true
            lastSearch = time
        }
        let searchGeneration = generation
        lock.unlock()
        if starts {
            work.async { [weak self] in self?.search(pixels, at: time, generation: searchGeneration) }
        }
        return current.map { Self.scaled($0, to: extent) }
    }

    private func search(_ pixels: CVPixelBuffer, at time: Double, generation searchGeneration: Int) {
        let request = VNDetectFaceRectanglesRequest()
        let succeeded = (try? VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])) != nil
        let faces = (request.results ?? []).map(\.boundingBox)
        lock.lock()
        defer { lock.unlock() }
        searching = false
        guard succeeded, generation == searchGeneration else { return }
        if !faces.isEmpty {
            found = faces
            lastSeen = time
        } else if time - lastSeen > 0.6 {
            found = []
        }
    }

    static func faces(in image: CIImage) -> [CGRect] {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return [] }
        let request = VNDetectFaceRectanglesRequest()
        let fit = min(1, 1600 / max(extent.width, extent.height))
        let sample = image.transformed(by: CGAffineTransform(a: fit, b: 0, c: 0, d: fit,
                                                            tx: -extent.minX * fit, ty: -extent.minY * fit))
        guard (try? VNImageRequestHandler(ciImage: sample, orientation: .up).perform([request])) != nil else { return [] }
        return (request.results ?? []).map { scaled($0.boundingBox, to: extent) }
    }

    private static func scaled(_ box: CGRect, to extent: CGRect) -> CGRect {
        CGRect(x: extent.minX + box.minX * extent.width, y: extent.minY + box.minY * extent.height,
               width: box.width * extent.width, height: box.height * extent.height)
    }
}
