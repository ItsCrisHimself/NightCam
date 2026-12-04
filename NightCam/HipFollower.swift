import CoreImage
import Vision
import simd

struct HipAnchor {
    var joint: SIMD2<Double>
    var waistLift: Double
    let aspect: Double

    func target(offset: CGPoint) -> CGPoint {
        CGPoint(x: min(1, max(0, CGFloat(joint.x) + offset.x)),
                y: min(1, max(0, CGFloat(joint.y - waistLift) + offset.y)))
    }
}

// Vision is run serially, away from the capture and rendering queue.
private final class HipLocator {
    private let pose = VNDetectHumanBodyPoseRequest()
    private var seed: (pixels: CVPixelBuffer, anchor: HipAnchor, time: Double)?
    private var motion: (handler: VNSequenceRequestHandler, request: VNTrackObjectRequest)?

    func reset() {
        seed = nil
        motion = nil
    }

    func locate(in handler: VNImageRequestHandler, aspect: Double, near preferred: SIMD2<Double>,
                previous: HipAnchor?) -> HipAnchor? {
        guard (try? handler.perform([pose])) != nil else { return nil }
        var best: HipAnchor?
        var bestScore = -Double.infinity
        for observation in pose.results ?? [] {
            guard let points = try? observation.recognizedPoints(.torso) else { continue }
            func point(_ name: VNHumanBodyPoseObservation.JointName, minimum: Float) -> VNRecognizedPoint? {
                guard let joint = points[name], joint.confidence >= minimum,
                      (0...1).contains(joint.location.x), (0...1).contains(joint.location.y) else { return nil }
                return joint
            }
            let left = point(.leftHip, minimum: 0.22)
            let right = point(.rightHip, minimum: 0.22)
            let root = point(.root, minimum: 0.24)
            let joint: SIMD2<Double>
            let confidence: Double
            if let left = left, let right = right,
               simd_distance(Self.position(left), Self.position(right)) < 0.35 {
                joint = (Self.position(left) + Self.position(right)) * 0.5
                confidence = Double(min(left.confidence, right.confidence)) + 0.12
            } else if let root = root {
                joint = Self.position(root)
                confidence = Double(root.confidence) + 0.07
            } else if let visible = [left, right].compactMap({ $0 }).max(by: { $0.confidence < $1.confidence }),
                      visible.confidence >= 0.32 {
                joint = Self.position(visible)
                confidence = Double(visible.confidence)
            } else { continue }

            let distance = simd_distance(joint, preferred)
            guard previous == nil || distance < 0.23 else { continue }
            let shoulders = [point(.leftShoulder, minimum: 0.23), point(.rightShoulder, minimum: 0.23)].compactMap { $0 }
            let shoulderY: Double? = shoulders.isEmpty ? point(.neck, minimum: 0.25).map { Self.position($0).y }
                : shoulders.map { Self.position($0).y }.reduce(0, +) / Double(shoulders.count)
            let trunk = shoulderY.map { joint.y - $0 } ?? 0
            let lift = (0.085...0.62).contains(trunk) ? min(0.12, trunk * 0.20) : previous?.waistLift ?? 0.035
            let score = confidence - distance * (previous == nil ? 1.45 : 3.4)
            if score > bestScore {
                best = HipAnchor(joint: joint, waistLift: lift, aspect: aspect)
                bestScore = score
            }
        }
        return best
    }

    func update(_ pixels: CVPixelBuffer, aspect: Double, near preferred: SIMD2<Double>,
                previous: HipAnchor?, at time: Double) -> HipAnchor? {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up)
        if let anchor = locate(in: handler, aspect: aspect, near: preferred, previous: previous) {
            seed = (pixels, anchor, time)
            motion = nil
            return anchor
        }

        // Follow a small patch around the last hip during short gaps in the joint observations.
        guard let seed = seed, time - seed.time <= 0.60, abs(seed.anchor.aspect - aspect) < 0.04 else {
            reset()
            return nil
        }
        if motion == nil {
            let center = seed.anchor.joint
            let height = max(0.08, min(0.19, seed.anchor.waistLift * 2.1))
            let width = min(0.34, max(0.11, height * aspect * 1.18))
            let box = CGRect(x: center.x - width / 2, y: 1 - center.y - height / 2, width: width, height: height)
            guard CGRect(x: 0, y: 0, width: 1, height: 1).contains(box) else { return nil }
            let request = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: box))
            request.trackingLevel = .fast
            let sequence = VNSequenceRequestHandler()
            guard (try? sequence.perform([request], on: seed.pixels, orientation: .up)) != nil else { return nil }
            if let initial = request.results?.first as? VNDetectedObjectObservation, initial.confidence >= 0.52 {
                request.inputObservation = initial
            }
            motion = (sequence, request)
        }
        guard let motion = motion,
              (try? motion.handler.perform([motion.request], on: pixels, orientation: .up)) != nil,
              let hit = motion.request.results?.first as? VNDetectedObjectObservation,
              hit.confidence >= 0.52 else { return nil }
        let center = SIMD2(Double(hit.boundingBox.midX), 1 - Double(hit.boundingBox.midY))
        guard (0...1).contains(center.x), (0...1).contains(center.y),
              simd_distance(center, preferred) < 0.13, simd_distance(center, seed.anchor.joint) < 0.25 else { return nil }
        motion.request.inputObservation = hit
        var anchor = seed.anchor
        anchor.joint = center
        return anchor
    }

    private static func position(_ joint: VNRecognizedPoint) -> SIMD2<Double> {
        SIMD2(Double(joint.location.x), 1 - Double(joint.location.y))
    }
}

final class HipFollower {
    struct Update {
        let anchor: HipAnchor?
        let visibility: Double
        let status: TorsoTrackingStatus
    }

    private let captureQueue: DispatchQueue
    private let analysisQueue = DispatchQueue(label: "com.nightcam.hips", qos: .userInitiated)
    private let locator = HipLocator()
    private var generation = 0
    private var pending = false
    private var nextAnalysis = 0.0
    private var measuredAt = 0.0
    private var lastFrame = 0.0
    private var target: HipAnchor?
    private var displayed: HipAnchor?
    private var visibility = 0.0

    init(captureQueue: DispatchQueue) { self.captureQueue = captureQueue }

    var captureReference: HipAnchor? {
        ProcessInfo.processInfo.systemUptime - measuredAt < 0.37 ? displayed ?? target : nil
    }

    func reset() {
        generation += 1
        nextAnalysis = 0
        measuredAt = 0
        lastFrame = 0
        target = nil
        displayed = nil
        visibility = 0
        analysisQueue.async { [weak self] in self?.locator.reset() }
    }

    /// `preferred` is a rough hip position in UI coordinates, used to pick the right person at first.
    func update(_ pixels: CVPixelBuffer, aspect: Double, preferred: CGPoint) -> Update {
        let now = ProcessInfo.processInfo.systemUptime
        let age = now - measuredAt
        let elapsed = min(0.12, max(1 / 120.0, now - lastFrame))
        lastFrame = now
        if !pending, now >= nextAnalysis {
            let prior = age < 0.70 ? target : nil
            analyze(pixels, aspect: aspect, previous: prior, preferred: prior?.joint ??
                    SIMD2(Double(preferred.x), Double(preferred.y)), at: now)
        }

        let desired = target == nil ? 0 : min(1, max(0, (0.68 - age) / 0.33))
        visibility += (desired - visibility) * (1 - exp(-elapsed / 0.065))
        guard let target = target, visibility > 0.012 else {
            displayed = nil
            return Update(anchor: nil, visibility: 0, status: .searching)
        }
        var position = displayed ?? target
        let delta = target.joint - position.joint
        let distance = simd_length(delta)
        if distance > 0.0024 {
            let response = min(0.17, max(0.046, 0.17 - distance * 2.1))
            position.joint += delta * (1 - exp(-elapsed / response))
        }
        position.waistLift += (target.waistLift - position.waistLift) * (1 - exp(-elapsed / 0.23))
        displayed = position
        return Update(anchor: position, visibility: visibility, status: age < 0.35 ? .tracking : .searching)
    }

    private func analyze(_ pixels: CVPixelBuffer, aspect: Double, previous: HipAnchor?,
                         preferred: SIMD2<Double>, at time: Double) {
        pending = true
        nextAnalysis = time + 0.073
        let ticket = generation
        analysisQueue.async { [weak self] in
            guard let self = self else { return }
            let anchor = self.locator.update(pixels, aspect: aspect, near: preferred, previous: previous, at: time)
            self.captureQueue.async {
                self.pending = false
                guard self.generation == ticket, let anchor = anchor,
                      ProcessInfo.processInfo.systemUptime - time < 0.35 else { return }
                if time - self.measuredAt > 0.68 {
                    self.displayed = nil
                    self.visibility = 0
                }
                self.target = anchor
                self.measuredAt = time
            }
        }
    }

    /// Finds the hips in a still photo, starting from the live preview's last position when it matches.
    static func photoAnchor(for image: CIImage, preferred: CGPoint, reference: HipAnchor?) -> HipAnchor? {
        let size = image.extent.size
        guard size.width > 0, size.height > 0 else { return nil }
        let aspect = Double(size.height / size.width)
        let previous = reference.flatMap { abs($0.aspect - aspect) < 0.07 ? $0 : nil }
        let scale = min(1, 1152 / max(size.width, size.height))
        let normalized = image.transformed(by: CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                                                tx: -image.extent.minX * scale, ty: -image.extent.minY * scale))
        let handler = VNImageRequestHandler(ciImage: normalized, orientation: .up)
        let start = previous?.joint ?? SIMD2(Double(preferred.x), Double(preferred.y))
        return HipLocator().locate(in: handler, aspect: aspect, near: start, previous: previous) ?? previous
    }

    static func reshapePhoto(_ image: CIImage, settings: TorsoReshapeSettings, reference: HipAnchor?) -> CIImage? {
        guard TorsoWarp.isManualAvailable else { return nil }
        let preferred = CGPoint(x: settings.manual.center.x, y: settings.manual.center.y + 0.035)
        guard let anchor = photoAnchor(for: image, preferred: preferred, reference: reference) else { return nil }
        return TorsoWarp.applyManual(to: image, settings: settings,
                                    following: anchor.target(offset: settings.manual.followOffset))
    }
}
