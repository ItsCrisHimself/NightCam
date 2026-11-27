import CoreImage
import Vision
import simd

enum TorsoWarp {
    private static let kernel: CIWarpKernel? = {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib"),
              let library = try? Data(contentsOf: url) else { return nil }
        return try? CIWarpKernel(functionName: "reshapeTorso", fromMetalLibraryData: library)
    }()

    static var isAvailable: Bool { kernel != nil }

    static func apply(to image: CIImage, geometry: TorsoGeometry, strength: Double) -> CIImage? {
        let extent = image.extent
        let width = Double(extent.width)
        let shift = min(1, max(0, strength)) * 0.24
        let delta = geometry.shoulders - geometry.hips
        let length = simd_length(delta)
        guard length > 0, shift > 0, width > 0 else { return image }
        let axis = delta / length
        let hipsAndAxis = CIVector(x: extent.minX + CGFloat(geometry.hips.x * width),
                                   y: extent.minY + CGFloat(geometry.hips.y * width),
                                   z: CGFloat(axis.x), w: CGFloat(axis.y))
        let lengthAndAmount = CIVector(x: CGFloat(length * width), y: CGFloat(shift))
        let left = vector(geometry.left * width)
        let right = vector(geometry.right * width)
        let farthestEdge = max(geometry.left.max(), geometry.right.max())
        let padding = CGFloat(ceil(1.3 * farthestEdge * width * shift) + 2)
        return kernel?.apply(extent: extent, roiCallback: { _, rect in
            rect.insetBy(dx: -padding, dy: -padding).intersection(extent)
        }, image: image, arguments: [hipsAndAxis, lengthAndAmount, left, right])
    }

    private static func vector(_ values: SIMD3<Double>) -> CIVector {
        CIVector(x: CGFloat(values.x), y: CGFloat(values.y), z: CGFloat(values.z))
    }
}

final class TorsoTracker {
    private let captureQueue: DispatchQueue
    private let analysisQueue = DispatchQueue(label: "com.nightcam.torso", qos: .userInitiated)
    private lazy var detector = TorsoDetector(quality: .fast)

    // The capture queue owns all tracking state. Only the detector runs on the analysis queue.
    private var pending = false
    private var generation = 0
    private var nextAnalysis = 0.0
    private var latest: (geometry: TorsoGeometry, time: Double)?

    init(captureQueue: DispatchQueue) { self.captureQueue = captureQueue }

    var subjectCenter: SIMD2<Double>? { current(at: ProcessInfo.processInfo.systemUptime)?.geometry.subjectCenter }

    func reset() {
        generation += 1
        nextAnalysis = 0
        latest = nil
    }

    func process(_ pixels: CVPixelBuffer, image: CIImage, strength: Double) -> (CIImage, TorsoTrackingStatus) {
        guard TorsoWarp.isAvailable else { return (image, .unavailable) }
        let now = ProcessInfo.processInfo.systemUptime
        let sample = current(at: now)
        if !pending, now >= nextAnalysis {
            analyze(pixels, aspect: Double(image.extent.height / image.extent.width), at: now,
                    near: sample?.geometry.subjectCenter)
        }
        guard let sample = sample else { return (image, .searching) }
        let opacity = min(1, (0.44 - (now - sample.time)) / 0.16)
        guard let result = TorsoWarp.apply(to: image, geometry: sample.geometry, strength: strength * opacity) else {
            return (image, .unavailable)
        }
        return (result, .tracking)
    }

    private func current(at time: Double) -> (geometry: TorsoGeometry, time: Double)? {
        guard let latest = latest, time - latest.time < 0.44 else { return nil }
        return latest
    }

    private func analyze(_ pixels: CVPixelBuffer, aspect: Double, at time: Double, near preferred: SIMD2<Double>?) {
        pending = true
        nextAnalysis = time + 0.10
        let ticket = generation
        analysisQueue.async { [weak self] in
            guard let self = self else { return }
            let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up)
            let geometry = self.detector.detect(in: handler, aspect: aspect, near: preferred)
            self.captureQueue.async {
                self.pending = false
                guard self.generation == ticket, let geometry = geometry else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard now - time < 0.44 else { return }
                let previous = self.current(at: now)?.geometry
                self.latest = (previous?.following(geometry) ?? geometry, time)
            }
        }
    }

    static func reshapePhoto(_ image: CIImage, strength: Double, near preferred: SIMD2<Double>?) -> CIImage? {
        guard TorsoWarp.isAvailable, strength > 0 else { return nil }
        let size = image.extent.size
        let scale = min(1, 1152 / max(size.width, size.height))
        let sample = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let handler = VNImageRequestHandler(ciImage: sample, orientation: .up)
        let detector = TorsoDetector(quality: .accurate)
        guard let geometry = detector.detect(in: handler, aspect: Double(size.height / size.width), near: preferred) else {
            return nil
        }
        return TorsoWarp.apply(to: image, geometry: geometry, strength: strength)
    }
}
