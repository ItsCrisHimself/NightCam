import CoreImage
import Vision
import simd

enum TorsoWarp {
    private static let kernel = makeKernel(named: "reshapeTorso")
    private static let manualKernel = makeKernel(named: "reshapeFixedTorso")

    static var isAvailable: Bool { kernel != nil }
    static var isManualAvailable: Bool { manualKernel != nil }

    private static func makeKernel(named name: String) -> CIWarpKernel? {
        guard let library = ImageKernels.library else { return nil }
        return try? CIWarpKernel(functionName: name, fromMetalLibraryData: library)
    }

    static func applyManual(to image: CIImage, settings: TorsoReshapeSettings,
                            following center: CGPoint? = nil, visibility: Double = 1) -> CIImage? {
        let extent = image.extent
        let amount = min(1, max(0, settings.strength)) * 0.23 * visibility
        guard amount > 0, extent.width > 0, extent.height > 0 else { return image }
        let guide = settings.manual.guide(in: CGRect(origin: .zero, size: extent.size), following: center)
        let target = CIVector(x: extent.minX + guide.midX, y: extent.maxY - guide.midY,
                              z: guide.width / 2, w: guide.height / 2)
        let reshape = CIVector(x: CGFloat(amount), y: CGFloat(settings.manual.profile.direction),
                               z: ManualTorsoTarget.guideToWaistRatio)
        let padding = ceil(guide.width / 2 * CGFloat(amount)) + 2
        return manualKernel?.apply(extent: extent, roiCallback: { _, rect in
            let needed = rect.insetBy(dx: -padding, dy: -1)
            return center == nil ? needed.intersection(extent) : needed
        }, image: center == nil ? image : image.clampedToExtent(), arguments: [target, reshape])
    }

    static func apply(to image: CIImage, pose: TorsoPose, outline: TorsoOutline,
                      settings: TorsoReshapeSettings, visibility: Double = 1) -> CIImage? {
        let extent = image.extent
        let width = Double(extent.width)
        let amount = min(1, max(0, settings.strength)) * visibility * 0.20
        let length = pose.length
        guard length > 0, amount > 0, width > 0 else { return image }
        let axis = pose.up
        let hipsAndAxis = CIVector(x: extent.minX + CGFloat(pose.hips.x * width),
                                   y: extent.minY + CGFloat(pose.hips.y * width),
                                   z: CGFloat(axis.x), w: CGFloat(axis.y))
        let direction = profileBias(settings.profile, pose: pose, outline: outline)
        let shape = vector(SIMD4(length * width, amount, settings.height * 0.25, direction))
        let left = vector(outline.left)
        let right = vector(outline.right)
        let arms = pose.arms.map { arm in
            guard let arm = arm else { return vector(SIMD4(0, 4, 0, 4)) }
            let start = (arm.start - pose.hips) / length
            let end = (arm.end - pose.hips) / length
            return vector(SIMD4(simd_dot(start, pose.across), simd_dot(start, axis),
                                simd_dot(end, pose.across), simd_dot(end, axis)))
        }
        let farthestEdge = max(outline.left.max(), outline.right.max())
        let padding = CGFloat(ceil(1.3 * farthestEdge * length * width * amount) + 2)
        return kernel?.apply(extent: extent, roiCallback: { _, rect in
            rect.insetBy(dx: -padding, dy: -padding).intersection(extent)
        }, image: image, arguments: [hipsAndAxis, shape, left, right] + arms)
    }

    private static func profileBias(_ profile: TorsoProfile, pose: TorsoPose, outline: TorsoOutline) -> Double {
        guard profile == .auto else { return profile.direction }
        let profileAmount = min(1, max(0, (0.48 - pose.projectedBreadth) / 0.30))
        let asymmetry = (outline.right.y + outline.right.z) - (outline.left.y + outline.left.z)
        return profileAmount * min(0.56, max(-0.56, asymmetry * 2))
    }

    private static func vector(_ values: SIMD4<Double>) -> CIVector {
        CIVector(x: CGFloat(values.x), y: CGFloat(values.y), z: CGFloat(values.z), w: CGFloat(values.w))
    }
}

final class TorsoTracker {
    private let captureQueue: DispatchQueue
    private let analysisQueue = DispatchQueue(label: "com.nightcam.torso", qos: .userInitiated)
    private lazy var detector = TorsoDetector(quality: .fast)

    // The capture queue owns tracking and rendering state. Analysis skips frames while busy.
    private var pending = false
    private var generation = 0
    private var nextAnalysis = 0.0
    private var targetPose: TorsoPose?
    private var targetOutline: TorsoOutline?
    private var renderedPose: TorsoPose?
    private var renderedOutline: TorsoOutline?
    private var armTimes = [Double](repeating: 0, count: 4)
    private var lastPoseTime = 0.0
    private var lastOutlineTime = 0.0
    private var lastFrameTime = 0.0
    private var visibility = 0.0

    init(captureQueue: DispatchQueue) { self.captureQueue = captureQueue }

    var captureReference: TorsoDetection? {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPoseTime < 0.40, let pose = targetPose else { return nil }
        return TorsoDetection(pose: pose, outline: now - lastOutlineTime < 0.70 ? targetOutline : nil)
    }

    func reset() {
        generation += 1
        nextAnalysis = 0
        targetPose = nil
        targetOutline = nil
        renderedPose = nil
        renderedOutline = nil
        armTimes = [Double](repeating: 0, count: 4)
        lastPoseTime = 0
        lastOutlineTime = 0
        lastFrameTime = 0
        visibility = 0
    }

    func process(_ pixels: CVPixelBuffer, image: CIImage,
                 settings: TorsoReshapeSettings) -> (CIImage, TorsoTrackingStatus) {
        guard TorsoWarp.isAvailable else { return (image, .unavailable) }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = min(0.10, max(1 / 120.0, now - lastFrameTime))
        lastFrameTime = now
        if !pending, now >= nextAnalysis {
            analyze(pixels, aspect: Double(image.extent.height / image.extent.width), at: now)
        }

        let poseAge = now - lastPoseTime
        let outlineAge = now - lastOutlineTime
        let poseVisibility = min(1, max(0, (1.02 - poseAge) / 0.44))
        let outlineVisibility = min(1, max(0, (1.8 - outlineAge) / 0.65))
        let desired = min(poseVisibility, outlineVisibility)
        visibility += (desired - visibility) * (1 - exp(-elapsed / 0.105))
        guard visibility > 0.012, let nextPose = targetPose, let nextOutline = targetOutline else {
            if desired == 0 {
                renderedPose = nil
                renderedOutline = nil
            }
            return (image, .searching)
        }

        let pose = renderedPose?.following(nextPose, fraction: 1 - exp(-elapsed / 0.049)) ?? nextPose
        let outline = renderedOutline?.following(nextOutline, fraction: 1 - exp(-elapsed / 0.14)) ?? nextOutline
        renderedPose = pose
        renderedOutline = outline
        guard let reshaped = TorsoWarp.apply(to: image, pose: pose, outline: outline,
                                             settings: settings, visibility: visibility) else {
            return (image, .unavailable)
        }
        return (reshaped, .tracking)
    }

    private func analyze(_ pixels: CVPixelBuffer, aspect: Double, at time: Double) {
        pending = true
        nextAnalysis = time + 0.083
        let ticket = generation
        let previous = time - lastPoseTime < 0.65 ? targetPose : nil
        let outline = previous != nil && time - lastOutlineTime < 1.15 ? targetOutline : nil
        analysisQueue.async { [weak self] in
            guard let self = self else { return }
            let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up)
            let detection = self.detector.detect(in: handler, aspect: aspect, near: previous?.center,
                                                 previous: previous, outline: outline)
            self.captureQueue.async {
                self.pending = false
                guard self.generation == ticket, let detection = detection else { return }
                let finished = ProcessInfo.processInfo.systemUptime
                guard finished - time < 0.70 else { return }
                self.accept(detection, at: finished)
            }
        }
    }

    private func accept(_ detection: TorsoDetection, at time: Double) {
        let next = detection.pose
        let old = targetPose
        let movement = old.map { simd_distance($0.center, next.center) } ?? .infinity
        if movement > 0.24 || time - lastPoseTime > 1.02 {
            targetOutline = nil
            renderedOutline = nil
            renderedPose = nil
            visibility = 0
            armTimes = [Double](repeating: 0, count: 4)
        }
        let translatedArms = next.arms.enumerated().map { index, segment -> ArmSegment? in
            if let segment = segment {
                armTimes[index] = time
                return segment
            }
            guard let old = old, time - armTimes[index] < 0.29 else { return nil }
            return old.arms[index]?.shifted(by: next.hips - old.hips)
        }
        targetPose = next.withArms(translatedArms)
        lastPoseTime = time
        if let measured = detection.outline {
            targetOutline = targetOutline?.following(measured, fraction: 0.70) ?? measured
            lastOutlineTime = time
        }
    }

    static func reshapePhoto(_ image: CIImage, settings: TorsoReshapeSettings,
                             reference: TorsoDetection?) -> CIImage? {
        guard TorsoWarp.isAvailable, settings.strength > 0 else { return nil }
        let size = image.extent.size
        let scale = min(1, 1152 / max(size.width, size.height))
        let sample = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let handler = VNImageRequestHandler(ciImage: sample, orientation: .up)
        let detector = TorsoDetector(quality: .accurate)
        let aspect = Double(size.height / size.width)
        let prior = reference.flatMap { abs($0.pose.aspect - aspect) < 0.045 ? $0 : nil }
        guard let detection = detector.detect(in: handler, aspect: aspect, near: reference?.pose.center,
                                               previous: prior?.pose, outline: prior?.outline) else { return nil }
        let match = prior.flatMap { previous in
            let centered = simd_distance(detection.pose.center, previous.pose.center) < 0.075
            let aligned = simd_dot(detection.pose.up, previous.pose.up) > 0.94
            let scale = detection.pose.length / previous.pose.length
            return centered && aligned && (0.85...1.15).contains(scale) ? previous : nil
        }
        guard let outline = detection.outline ?? match?.outline else { return nil }
        let pose = detection.pose
        let protectedPose = match.map { previous in
            let arms = zip(pose.arms, previous.pose.arms).map { arm, priorArm in
                arm ?? priorArm?.shifted(by: pose.hips - previous.pose.hips)
            }
            return pose.withArms(arms)
        } ?? pose
        return TorsoWarp.apply(to: image, pose: protectedPose, outline: outline, settings: settings)
    }
}
