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

/// Finds your hips with Vision's body pose, one look at a time, away from the camera queue. Positions are
/// fractions of the frame with the origin at the top left.
private final class HipLocator {
    private struct Joint {
        let position: SIMD2<Double>
        let confidence: Double
    }

    private struct Body {
        let joints: [VNHumanBodyPoseObservation.JointName: Joint]

        func joint(_ name: VNHumanBodyPoseObservation.JointName, _ minimum: Double) -> Joint? {
            guard let joint = joints[name], joint.confidence >= minimum else { return nil }
            return joint
        }

        /// The middle of a left and a right joint, when both are seen.
        func pair(_ first: VNHumanBodyPoseObservation.JointName, _ second: VNHumanBodyPoseObservation.JointName,
                  _ minimum: Double) -> Joint? {
            guard let one = joint(first, minimum), let other = joint(second, minimum) else { return nil }
            return Joint(position: (one.position + other.position) * 0.5, confidence: min(one.confidence, other.confidence))
        }
    }

    /// Ways of placing the hip center.
    private enum Estimate {
        case hips, root, leftHip, rightHip, legs
    }

    /// A body Vision found, with its hip center.
    private struct Option {
        let body: Body
        let found: [Estimate: Joint]
        let kind: Estimate
        let hip: Joint
        /// How tall the body is, as a fraction of the frame's height.
        let size: Double
    }

    private let pose = VNDetectHumanBodyPoseRequest()
    /// Where you were last seen, with room to move. Vision looks there first, so you fill more of what it
    /// sees, which finds you far more surely from across the room and at the edges of the picture.
    private var focus: CGRect?
    /// How far each fallback sits from the true hip center, learned while both hips are seen, so switching
    /// between them doesn't make the waist jump sideways.
    private var corrections = [Estimate: SIMD2<Double>]()
    /// The waist's height above the hips, learned slowly: lifting an arm moves the shoulders, not the waist.
    private var lift: Double?
    private var liftMisses = 0
    private var seed: (pixels: CVPixelBuffer, anchor: HipAnchor, time: Double)?
    private var motion: (handler: VNSequenceRequestHandler, request: VNTrackObjectRequest)?
    /// Looks so far, for the check of the whole picture about once a second.
    private var looks = 0
    /// How tall the followed body is, as a fraction of the frame's height.
    private var followedSize = 0.0
    /// Someone clearly bigger than the followed body, and how many checks in a row found them there.
    private var rival: (position: SIMD2<Double>, seen: Int)?
    private static let checkEvery = 12

    func reset() {
        focus = nil
        corrections = [:]
        lift = nil
        liftMisses = 0
        seed = nil
        motion = nil
        looks = 0
        followedSize = 0
        rival = nil
    }

    /// `previous` is where you were last found, when that was recent.
    func locate(in image: CIImage, aspect: Double, near preferred: SIMD2<Double>, previous: HipAnchor?) -> HipAnchor? {
        looks += 1
        var everyone: [Body]?
        if let previous = previous, looks % Self.checkEvery == 0 {
            // About once a second the whole picture is checked too, not just the area around who's followed,
            // so the waist can't stay stuck on something else while you stand outside that area.
            let all = bodies(in: image, region: nil)
            everyone = all
            PerfMeter.shared.count("hips.checks")
            if let anchor = bigger(than: previous, in: all, aspect: aspect) { return anchor }
        }
        if let region = focus,
           let anchor = choose(bodies(in: image, region: region), aspect: aspect, near: preferred, previous: previous) {
            return anchor
        }
        focus = nil
        return choose(everyone ?? bodies(in: image, region: nil), aspect: aspect, near: preferred, previous: previous)
    }

    func update(_ pixels: CVPixelBuffer, aspect: Double, near preferred: SIMD2<Double>,
                previous: HipAnchor?, at time: Double) -> HipAnchor? {
        if let anchor = locate(in: CIImage(cvPixelBuffer: pixels), aspect: aspect, near: preferred, previous: previous) {
            seed = (pixels, anchor, time)
            motion = nil
            return anchor
        }

        // Follow a small patch around the last hip during short gaps in the joint observations.
        guard let seed = seed, time - seed.time <= 0.60, abs(seed.anchor.aspect - aspect) < 0.04 else {
            self.seed = nil
            motion = nil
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
        PerfMeter.shared.count("hips.by.motion")
        return anchor
    }

    /// Every body Vision finds in `region` (fractions of the frame, top-left origin), or in the whole picture.
    private func bodies(in image: CIImage, region: CGRect?) -> [Body] {
        let extent = image.extent
        guard !extent.isInfinite, extent.width >= 32, extent.height >= 32 else { return [] }
        var area = extent
        if let region = region {
            area = CGRect(x: extent.minX + region.minX * extent.width,
                          y: extent.maxY - region.maxY * extent.height,
                          width: region.width * extent.width,
                          height: region.height * extent.height).integral.intersection(extent)
            guard area.width >= 32, area.height >= 32 else { return [] }
        }
        let crop = image.cropped(to: area).transformed(by: CGAffineTransform(translationX: -area.minX, y: -area.minY))
        guard (try? VNImageRequestHandler(ciImage: crop, orientation: .up).perform([pose])) != nil else { return [] }
        // The searched area as fractions of the frame, top-left origin.
        let left = Double((area.minX - extent.minX) / extent.width)
        let top = Double((extent.maxY - area.maxY) / extent.height)
        let width = Double(area.width / extent.width)
        let height = Double(area.height / extent.height)
        var found = [Body]()
        for observation in pose.results ?? [] {
            guard let points = try? observation.recognizedPoints(.all) else { continue }
            var joints = [VNHumanBodyPoseObservation.JointName: Joint]()
            for (name, point) in points where point.confidence >= 0.1 {
                let x = Double(point.location.x)
                let y = Double(point.location.y)
                guard (0...1).contains(x), (0...1).contains(y) else { continue }
                joints[name] = Joint(position: SIMD2(left + x * width, top + (1 - y) * height),
                                     confidence: Double(point.confidence))
            }
            if !joints.isEmpty { found.append(Body(joints: joints)) }
        }
        return found
    }

    private func choose(_ bodies: [Body], aspect: Double, near preferred: SIMD2<Double>,
                        previous: HipAnchor?) -> HipAnchor? {
        PerfMeter.shared.sample("hips.bodies", Double(bodies.count))
        let options = bodies.compactMap { measured($0) }
        guard !options.isEmpty else { return nil }
        // With one person in view there's no one to mix you up with, so you're followed wherever you go and
        // only a wild jump is doubted. With more people, the one nearest where you were is kept.
        let reach = previous == nil ? Double.infinity : options.count == 1 ? 0.45 : 0.25
        var best: Option?
        var bestScore = -Double.infinity
        for option in options {
            let distance = simd_distance(option.hip.position, preferred)
            guard distance < reach else { continue }
            // Starting out, the biggest body counts for more than the one nearest the middle: you're the one
            // nearest the camera, not a reflection, a picture or a screen.
            let score = previous == nil
                ? option.hip.confidence - distance * 1.45 + min(1, option.size) * 1.2
                : option.hip.confidence - distance * 3.4
            if score > bestScore {
                best = option
                bestScore = score
            }
        }
        guard let chosen = best else { return nil }
        return adopt(chosen, aspect: aspect, previous: previous)
    }

    private func measured(_ body: Body) -> Option? {
        let found = estimates(of: body)
        guard let hip = hipCenter(from: found) else { return nil }
        return Option(body: body, found: found, kind: hip.kind, hip: hip.joint, size: Self.size(of: body))
    }

    private func adopt(_ chosen: Option, aspect: Double, previous: HipAnchor?) -> HipAnchor {
        learn(from: chosen.found)
        learnLift(from: chosen.body, hip: chosen.hip.position)
        focus = Self.focusRegion(around: chosen.body, aspect: aspect)
        followedSize = chosen.size
        let anchor = HipAnchor(joint: chosen.hip.position, waistLift: lift ?? previous?.waistLift ?? 0.035, aspect: aspect)
        // For the lag log: where your hips are and how big you are in the picture, as numbers.
        PerfMeter.shared.count("hips.by.\(chosen.kind)")
        PerfMeter.shared.sample("hips.x", chosen.hip.position.x)
        PerfMeter.shared.sample("hips.y", chosen.hip.position.y)
        PerfMeter.shared.sample("hips.sure", chosen.hip.confidence)
        PerfMeter.shared.sample("hips.size", chosen.size)
        PerfMeter.shared.sample("hips.lift", anchor.waistLift)
        return anchor
    }

    /// Someone clearly bigger than the one followed, found there on two checks in a row, is taken to be you:
    /// you're the one nearest the camera. Otherwise the waist could stay on a reflection, a picture or a
    /// screen while you stood somewhere else.
    private func bigger(than previous: HipAnchor, in bodies: [Body], aspect: Double) -> HipAnchor? {
        var biggest: Option?
        for body in bodies {
            guard let option = measured(body), option.hip.confidence >= 0.3 else { continue }
            if option.size > (biggest?.size ?? 0) { biggest = option }
        }
        guard followedSize > 0, let big = biggest, big.size > followedSize * 1.4,
              simd_distance(big.hip.position, previous.joint) > 0.1 else {
            rival = nil
            return nil
        }
        let seen = rival.map { simd_distance($0.position, big.hip.position) < 0.15 ? $0.seen + 1 : 1 } ?? 1
        guard seen >= 2 else {
            rival = (big.hip.position, seen)
            return nil
        }
        rival = nil
        // Someone else: what was learned about the other body doesn't fit.
        corrections = [:]
        lift = nil
        liftMisses = 0
        PerfMeter.shared.count("hips.switched")
        return adopt(big, aspect: aspect, previous: nil)
    }

    /// How tall a body is, from its highest to its lowest joint, as a fraction of the frame's height.
    private static func size(of body: Body) -> Double {
        var top = 1.0
        var bottom = 0.0
        for joint in body.joints.values where joint.confidence >= 0.15 {
            top = min(top, joint.position.y)
            bottom = max(bottom, joint.position.y)
        }
        return max(0, bottom - top)
    }

    private func estimates(of body: Body) -> [Estimate: Joint] {
        var found = [Estimate: Joint]()
        if let left = body.joint(.leftHip, 0.18), let right = body.joint(.rightHip, 0.18),
           simd_distance(left.position, right.position) < 0.35 {
            found[.hips] = Joint(position: (left.position + right.position) * 0.5,
                                 confidence: min(left.confidence, right.confidence) + 0.12)
        }
        if let root = body.joint(.root, 0.18) {
            found[.root] = Joint(position: root.position, confidence: root.confidence + 0.07)
        }
        if let left = body.joint(.leftHip, 0.25) { found[.leftHip] = left }
        if let right = body.joint(.rightHip, 0.25) { found[.rightHip] = right }
        // From the shoulders and knees: the hips sit a little over halfway down between them.
        if let top = body.pair(.leftShoulder, .rightShoulder, 0.2) ?? body.joint(.neck, 0.25),
           let knees = body.pair(.leftKnee, .rightKnee, 0.2), knees.position.y > top.position.y + 0.08 {
            found[.legs] = Joint(position: top.position + (knees.position - top.position) * 0.54,
                                 confidence: min(top.confidence, knees.confidence) * 0.85)
        }
        return found
    }

    /// Both hips when they're seen. Otherwise a fallback, moved by what it was last off by, so the waist
    /// stays put when it takes over.
    private func hipCenter(from found: [Estimate: Joint]) -> (kind: Estimate, joint: Joint)? {
        if let hips = found[.hips] { return (.hips, hips) }
        let corrected: [Estimate] = [.root, .leftHip, .rightHip, .legs]
        for estimate in corrected {
            if let value = found[estimate], let correction = corrections[estimate] {
                return (estimate, Joint(position: value.position + correction, confidence: value.confidence))
            }
        }
        let plain: [Estimate] = [.root, .legs, .leftHip, .rightHip]
        for estimate in plain {
            if let value = found[estimate] { return (estimate, value) }
        }
        return nil
    }

    private func learn(from found: [Estimate: Joint]) {
        guard let truth = found[.hips]?.position else { return }
        for (estimate, value) in found where estimate != .hips {
            let error = truth - value.position
            if let known = corrections[estimate] {
                corrections[estimate] = known + (error - known) * 0.25
            } else {
                corrections[estimate] = error
            }
        }
    }

    private func learnLift(from body: Body, hip: SIMD2<Double>) {
        let shoulders = [body.joint(.leftShoulder, 0.23), body.joint(.rightShoulder, 0.23)].compactMap { $0 }
        var top: Double?
        if !shoulders.isEmpty {
            var sum = 0.0
            for shoulder in shoulders { sum += shoulder.position.y }
            top = sum / Double(shoulders.count)
        } else if let neck = body.joint(.neck, 0.25) {
            top = neck.position.y
        }
        guard let shoulderY = top else { return }
        let trunk = hip.y - shoulderY
        guard (0.085...0.62).contains(trunk) else { return }
        let measured = min(0.12, trunk * 0.20)
        guard let current = lift else {
            lift = measured
            return
        }
        if abs(measured - current) <= current * 0.3 + 0.003 {
            lift = current + (measured - current) * 0.12
            liftMisses = 0
        } else {
            // A big change that lasts (you walked closer or farther away) is taken; a brief one (an arm up) isn't.
            liftMisses += 1
            if liftMisses >= 10 {
                lift = measured
                liftMisses = 0
            }
        }
    }

    /// A box around the whole body with room to move, as fractions of the frame (top-left origin). Nil when
    /// that would be most of the frame anyway. `aspect` is the frame's height over its width.
    private static func focusRegion(around body: Body, aspect: Double) -> CGRect? {
        var minX = 1.0
        var minY = 1.0
        var maxX = 0.0
        var maxY = 0.0
        for joint in body.joints.values where joint.confidence >= 0.15 {
            minX = min(minX, joint.position.x)
            maxX = max(maxX, joint.position.x)
            minY = min(minY, joint.position.y)
            maxY = max(maxY, joint.position.y)
        }
        let tall = maxY - minY
        guard tall > 0.05, maxX >= minX, aspect > 0 else { return nil }
        // Room above and below of a quarter of the body's height, as much to each side, and never narrower
        // than 0.8 of its own height in pixels.
        let height = min(1, max(0.35, tall * 1.5))
        let width = min(1, max((maxX - minX) + tall * 0.5 * aspect, height * aspect * 0.8))
        guard width * height < 0.7 else { return nil }
        let x = min(max((minX + maxX) / 2 - width / 2, 0), 1 - width)
        let y = min(max((minY + maxY) / 2 - height / 2, 0), 1 - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

final class HipFollower {
    struct Update {
        let anchor: HipAnchor?
        let visibility: Double
        let status: TorsoTrackingStatus
    }

    /// How long the waist stays where you were last seen when Vision misses you, before it lets go.
    private static let hold = 1.5

    private let captureQueue: DispatchQueue
    private let analysisQueue = DispatchQueue(label: "com.nightcam.hips", qos: .userInitiated)
    private let locator = HipLocator()
    private var generation = 0
    /// Guards the two below, which the analysis queue sets. Results wait here for the next camera frame
    /// instead of in the camera queue's line: when the phone was hot and the camera queue was full, they
    /// arrived too late to use and the waist kept losing you.
    private let lock = NSLock()
    private var pending = false
    private var inbox: (anchor: HipAnchor?, time: Double, ticket: Int)?
    private var nextAnalysis = 0.0
    private var measuredAt = 0.0
    private var lastFrame = 0.0
    private var target: HipAnchor?
    private var displayed: HipAnchor?
    private var visibility = 0.0

    init(captureQueue: DispatchQueue) { self.captureQueue = captureQueue }

    var captureReference: HipAnchor? {
        ProcessInfo.processInfo.systemUptime - measuredAt < 1.0 ? displayed ?? target : nil
    }

    func reset() {
        generation += 1
        nextAnalysis = 0
        measuredAt = 0
        lastFrame = 0
        target = nil
        displayed = nil
        visibility = 0
        lock.lock()
        inbox = nil
        lock.unlock()
        analysisQueue.async { [weak self] in self?.locator.reset() }
    }

    /// `preferred` is a rough hip position in UI coordinates, used to pick the right person at first.
    func update(_ pixels: CVPixelBuffer, aspect: Double, preferred: CGPoint) -> Update {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let finished = inbox
        inbox = nil
        let busy = pending
        lock.unlock()
        if let finished = finished { take(finished) }
        let age = now - measuredAt
        let elapsed = min(0.12, max(1 / 120.0, now - lastFrame))
        lastFrame = now
        if !busy, now >= nextAnalysis {
            let prior = age < Self.hold ? target : nil
            analyze(pixels, aspect: aspect, previous: prior, preferred: prior?.joint ??
                    SIMD2(Double(preferred.x), Double(preferred.y)), at: now)
        }

        // A missed look or two keeps the waist where you were; it only fades once you've been gone a while.
        let desired = target == nil ? 0 : min(1, max(0, (Self.hold - age) / 0.4))
        visibility += (desired - visibility) * (1 - exp(-elapsed / 0.08))
        guard let target = target, visibility > 0.012 else {
            displayed = nil
            PerfMeter.shared.count("hips.lost")
            return Update(anchor: nil, visibility: 0, status: .searching)
        }
        var position = displayed ?? target
        let delta = target.joint - position.joint
        let distance = simd_length(delta)
        // Small wobbles in what Vision sees are smoothed away; real moves are followed quickly.
        let settle = min(1, max(0, (distance - 0.0015) / 0.0065))
        let response = min(0.28, max(0.07, 0.28 - distance * 3.5))
        position.joint += delta * (settle * (1 - exp(-elapsed / response)))
        position.waistLift += (target.waistLift - position.waistLift) * (1 - exp(-elapsed / 0.4))
        displayed = position
        PerfMeter.shared.count(age < 0.9 ? "hips.tracking" : "hips.holding")
        return Update(anchor: position, visibility: visibility, status: age < 0.9 ? .tracking : .searching)
    }

    private func analyze(_ pixels: CVPixelBuffer, aspect: Double, previous: HipAnchor?,
                         preferred: SIMD2<Double>, at time: Double) {
        lock.lock()
        pending = true
        lock.unlock()
        nextAnalysis = time + 0.073
        let ticket = generation
        analysisQueue.async { [weak self] in
            guard let self = self else { return }
            let started = ProcessInfo.processInfo.systemUptime
            let anchor = self.locator.update(pixels, aspect: aspect, near: preferred, previous: previous, at: time)
            PerfMeter.shared.time("hips.look", since: started)
            if anchor == nil { PerfMeter.shared.count("hips.missed") }
            self.lock.lock()
            self.pending = false
            self.inbox = (anchor, time, ticket)
            self.lock.unlock()
        }
    }

    /// Uses a finished look. Camera queue.
    private func take(_ look: (anchor: HipAnchor?, time: Double, ticket: Int)) {
        guard look.ticket == generation, let anchor = look.anchor else { return }
        // A look that took a while still counts when the phone is busy.
        guard ProcessInfo.processInfo.systemUptime - look.time < 0.9 else {
            PerfMeter.shared.count("hips.tooLate")
            return
        }
        if look.time - measuredAt > Self.hold {
            displayed = nil
            visibility = 0
            target = anchor
        } else if let current = target, simd_distance(current.joint, anchor.joint) < 0.04 {
            // Close to where you were: averaged with it, which steadies the jitter between looks.
            var steadied = anchor
            steadied.joint = current.joint + (anchor.joint - current.joint) * 0.55
            target = steadied
        } else {
            target = anchor
        }
        measuredAt = look.time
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
        let start = previous?.joint ?? SIMD2(Double(preferred.x), Double(preferred.y))
        return HipLocator().locate(in: normalized, aspect: aspect, near: start, previous: previous) ?? previous
    }

    static func reshapePhoto(_ image: CIImage, settings: TorsoReshapeSettings, reference: HipAnchor?) -> CIImage? {
        guard TorsoWarp.isManualAvailable else { return nil }
        let preferred = CGPoint(x: settings.manual.center.x, y: settings.manual.center.y + 0.035)
        guard let anchor = photoAnchor(for: image, preferred: preferred, reference: reference) else { return nil }
        return TorsoWarp.applyManual(to: image, settings: settings,
                                    following: anchor.target(offset: settings.manual.followOffset))
    }
}
