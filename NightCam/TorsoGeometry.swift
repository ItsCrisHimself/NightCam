import CoreGraphics
import Vision
import simd

enum TorsoReshapeMode: String, CaseIterable, Identifiable {
    case manual = "Manual"
    case tracking = "Auto"

    var id: Self { self }
}

enum TorsoProfile: String, CaseIterable, Identifiable {
    case auto = "Auto"
    case bellyLeft = "Belly left"
    case bellyRight = "Belly right"

    var id: Self { self }

    var direction: Double {
        switch self {
        case .auto: return 0
        case .bellyLeft: return -1
        case .bellyRight: return 1
        }
    }
}

struct TorsoReshapeSettings {
    var mode = TorsoReshapeMode.manual
    var strength = 0.0
    var height = 0.0
    var profile = TorsoProfile.auto
    var manual = ManualTorsoTarget()

    var isTracking: Bool { strength > 0 && mode == .tracking }
    var isFollowingHips: Bool { strength > 0 && mode == .manual && manual.followHips }
}

struct ManualTorsoTarget {
    static let widthRange = 0.16...0.76
    static let heightRange = 0.07...0.50
    static let guideToWaistRatio: CGFloat = 1.30

    var center = CGPoint(x: 0.5, y: 0.57)
    var width = 0.44
    var height = 0.23
    var profile = TorsoProfile.auto
    var followHips = false
    var followOffset = CGPoint.zero

    static func waistRadius(in guide: CGRect) -> CGFloat { guide.width / (2 * guideToWaistRatio) }

    // UI coordinates start at the top-left; sizes are fractions of the camera frame.
    func guide(in frame: CGRect, following followedCenter: CGPoint? = nil) -> CGRect {
        let width = CGFloat(min(Self.widthRange.upperBound, max(Self.widthRange.lowerBound, self.width)))
        let height = CGFloat(min(Self.heightRange.upperBound, max(Self.heightRange.lowerBound, self.height)))
        let centerX = followedCenter?.x ?? min(1 - width / 2, max(width / 2, center.x))
        let centerY = followedCenter?.y ?? min(1 - height / 2, max(height / 2, center.y))
        return CGRect(x: frame.minX + (centerX - width / 2) * frame.width,
                      y: frame.minY + (centerY - height / 2) * frame.height,
                      width: width * frame.width, height: height * frame.height)
    }
}

// Distances use image widths, giving both axes the same scale.
struct ArmSegment {
    let start: SIMD2<Double>
    let end: SIMD2<Double>
    let radius: Double

    func distance(to point: SIMD2<Double>) -> Double {
        let direction = end - start
        let position = simd_dot(point - start, direction) / max(simd_length_squared(direction), 0.000001)
        return simd_distance(point, start + direction * min(1, max(0, position)))
    }

    func shifted(by offset: SIMD2<Double>) -> ArmSegment {
        ArmSegment(start: start + offset, end: end + offset, radius: radius)
    }
}

struct TorsoPose {
    let hips: SIMD2<Double>
    let shoulders: SIMD2<Double>
    let aspect: Double
    let projectedBreadth: Double
    let arms: [ArmSegment?]

    var length: Double { simd_distance(hips, shoulders) }
    var up: SIMD2<Double> { (shoulders - hips) / length }
    var across: SIMD2<Double> { SIMD2(up.y, -up.x) }
    var center: SIMD2<Double> {
        let middle = (hips + shoulders) * 0.5
        return SIMD2(middle.x, middle.y / aspect)
    }

    init?(_ observation: VNHumanBodyPoseObservation, aspect: Double, previous: TorsoPose?) {
        guard let joints = try? observation.recognizedPoints(.all) else { return nil }
        func point(_ name: VNHumanBodyPoseObservation.JointName, confidence: Float = 0.20) -> SIMD2<Double>? {
            guard let joint = joints[name], joint.confidence >= confidence else { return nil }
            let x = Double(joint.location.x)
            let y = Double(joint.location.y)
            guard (0...1).contains(x), (0...1).contains(y) else { return nil }
            return SIMD2(x, y * aspect)
        }

        let leftShoulder = point(.leftShoulder)
        let rightShoulder = point(.rightShoulder)
        let leftHip = point(.leftHip, confidence: 0.16)
        let rightHip = point(.rightHip, confidence: 0.16)
        let neck = point(.neck)
        let root = point(.root, confidence: 0.16)
        var shoulders = Self.midpoint(leftShoulder, rightShoulder) ?? neck
        var hips = Self.midpoint(leftHip, rightHip) ?? root

        // A single visible shoulder/hip pair is useful in profile. Keep the pair on the same side.
        if let left = leftShoulder, let hip = leftHip, rightShoulder == nil || rightHip == nil {
            shoulders = shoulders ?? left
            hips = hips ?? hip
        } else if let right = rightShoulder, let hip = rightHip {
            shoulders = shoulders ?? right
            hips = hips ?? hip
        }
        shoulders = shoulders ?? leftShoulder ?? rightShoulder
        hips = hips ?? leftHip ?? rightHip

        if let previous = previous {
            let axis = previous.shoulders - previous.hips
            if let hips = hips, shoulders == nil, simd_distance(hips, previous.hips) < previous.length * 0.28 {
                shoulders = hips + axis
            }
            if let shoulders = shoulders, hips == nil,
               simd_distance(shoulders, previous.shoulders) < previous.length * 0.28 {
                hips = shoulders - axis
            }
        }
        guard let hips = hips, let shoulders = shoulders else { return nil }
        let delta = shoulders - hips
        let length = simd_length(delta)
        guard length > 0.105 * min(1, aspect), delta.y > 0.40 * length else { return nil }

        let across = SIMD2(delta.y, -delta.x) / length
        let spans = [(leftShoulder, rightShoulder), (leftHip, rightHip)].compactMap { pair -> Double? in
            guard let a = pair.0, let b = pair.1 else { return nil }
            return abs(simd_dot(a - b, across)) / length
        }
        let breadth = spans.isEmpty ? previous?.projectedBreadth ?? 0.22 : spans.reduce(0, +) / Double(spans.count)
        let up = delta / length
        self.init(hips: hips, shoulders: shoulders, aspect: aspect, projectedBreadth: breadth, arms:
            Self.arm(shoulder: leftShoulder, elbow: point(.leftElbow, confidence: 0.14),
                     wrist: point(.leftWrist, confidence: 0.14), length: length, up: up)
            + Self.arm(shoulder: rightShoulder, elbow: point(.rightElbow, confidence: 0.14),
                       wrist: point(.rightWrist, confidence: 0.14), length: length, up: up))
    }

    private init(hips: SIMD2<Double>, shoulders: SIMD2<Double>, aspect: Double,
                 projectedBreadth: Double, arms: [ArmSegment?]) {
        self.hips = hips
        self.shoulders = shoulders
        self.aspect = aspect
        self.projectedBreadth = projectedBreadth
        self.arms = arms
    }

    func following(_ next: TorsoPose, fraction: Double) -> TorsoPose {
        TorsoPose(hips: hips + (next.hips - hips) * fraction,
                  shoulders: shoulders + (next.shoulders - shoulders) * fraction, aspect: next.aspect,
                  projectedBreadth: projectedBreadth + (next.projectedBreadth - projectedBreadth) * fraction,
                  arms: next.arms)
    }

    func withArms(_ segments: [ArmSegment?]) -> TorsoPose {
        TorsoPose(hips: hips, shoulders: shoulders, aspect: aspect, projectedBreadth: projectedBreadth, arms: segments)
    }

    private static func midpoint(_ a: SIMD2<Double>?, _ b: SIMD2<Double>?) -> SIMD2<Double>? {
        guard let a = a, let b = b else { return nil }
        return (a + b) * 0.5
    }

    private static func arm(shoulder: SIMD2<Double>?, elbow: SIMD2<Double>?, wrist: SIMD2<Double>?,
                            length: Double, up: SIMD2<Double>) -> [ArmSegment?] {
        let upper = elbow.flatMap { end in
            shoulder.map { ArmSegment(start: $0, end: end, radius: length * 0.105) }
        }
        guard let wrist = wrist else {
            guard let elbow = elbow else { return [upper, nil] }
            let shoulderToElbow = shoulder.map { elbow - $0 } ?? (-up * length * 0.3)
            // A hanging arm with a hidden wrist still needs protection below the elbow.
            let hangsDown = simd_dot(shoulderToElbow, up) < -length * 0.14
            let end = hangsDown ? elbow - up * (length * 0.42) : elbow
            return [upper, ArmSegment(start: elbow, end: end, radius: length * 0.118)]
        }
        let start = elbow ?? wrist
        let extensionVector = wrist - start
        let extensionScale = min(0.34, length * 0.15 / max(0.0001, simd_length(extensionVector)))
        let lower = ArmSegment(start: start, end: wrist + extensionVector * extensionScale, radius: length * 0.118)
        return [upper, lower]
    }
}

struct TorsoOutline {
    // Left and right radii at four heights, measured as fractions of torso length.
    let left: SIMD4<Double>
    let right: SIMD4<Double>

    func following(_ next: TorsoOutline, fraction: Double) -> TorsoOutline {
        TorsoOutline(left: left + (next.left - left) * fraction, right: right + (next.right - right) * fraction)
    }
}

struct TorsoDetection {
    let pose: TorsoPose
    let outline: TorsoOutline?
}

final class TorsoDetector {
    private let pose = VNDetectHumanBodyPoseRequest()
    private let person = VNGeneratePersonSegmentationRequest()

    init(quality: VNGeneratePersonSegmentationRequest.QualityLevel) {
        person.qualityLevel = quality
        person.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    func detect(in handler: VNImageRequestHandler, aspect: Double, near preferred: SIMD2<Double>?,
                previous: TorsoPose?, outline: TorsoOutline?) -> TorsoDetection? {
        guard (try? handler.perform([pose])) != nil else { return nil }
        let poses = (pose.results ?? []).compactMap { TorsoPose($0, aspect: aspect, previous: previous) }
        let candidates = poses.filter { torso in
            guard let preferred = preferred else { return true }
            return simd_distance(torso.center, preferred) < 0.30
        }
        let selected = candidates.max { a, b in
            if let preferred = preferred {
                return simd_distance(a.center, preferred) > simd_distance(b.center, preferred)
            }
            return a.length / (1 + 2 * abs(a.center.x - 0.5)) < b.length / (1 + 2 * abs(b.center.x - 0.5))
        }
        guard let torso = selected else { return nil }
        guard (try? handler.perform([person])) != nil, let mask = person.results?.first?.pixelBuffer,
              CVPixelBufferLockBaseAddress(mask, .readOnly) == kCVReturnSuccess else {
            return TorsoDetection(pose: torso, outline: nil)
        }
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        let result = PersonMask(mask, aspect: aspect)?.measure(torso, fallback: outline)
        return TorsoDetection(pose: torso, outline: result)
    }
}

private struct PersonMask {
    let bytes: UnsafePointer<UInt8>
    let width: Int
    let height: Int
    let rowBytes: Int
    let aspect: Double

    init?(_ buffer: CVPixelBuffer, aspect: Double) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8,
              let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        bytes = UnsafePointer(base.assumingMemoryBound(to: UInt8.self))
        width = CVPixelBufferGetWidth(buffer)
        height = CVPixelBufferGetHeight(buffer)
        rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        self.aspect = aspect
    }

    func measure(_ torso: TorsoPose, fallback: TorsoOutline?) -> TorsoOutline? {
        let length = torso.length
        let step = max(1.15 / Double(width), length / 68)
        let arms = torso.arms.compactMap { $0 }
        let rows = [-0.12, 0.10, 0.31, 0.52].map { position in
            let samples = [position - 0.026, position, position + 0.026].map { row in
                measureRow(torso, height: row, step: step, arms: arms)
            }
            return (median(samples.compactMap { $0.0 }), median(samples.compactMap { $0.1 }))
        }
        let left = rows.map { $0.0 }
        let right = rows.map { $0.1 }
        guard left.compactMap({ $0 }).count + right.compactMap({ $0 }).count >= 2 else { return nil }
        return TorsoOutline(left: complete(left, other: right, fallback: fallback?.left),
                            right: complete(right, other: left, fallback: fallback?.right))
    }

    private func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) * 0.5
    }

    private func complete(_ side: [Double?], other: [Double?], fallback: SIMD4<Double>?) -> SIMD4<Double> {
        var values = SIMD4<Double>.zero
        for index in side.indices {
            let neighbor = side.indices.sorted { abs($0 - index) < abs($1 - index) }
                .compactMap { side[$0] }.first
            values[index] = side[index] ?? fallback?[index] ?? neighbor ?? other[index].map { $0 * 0.75 } ?? 0.22
        }
        return values
    }

    private func measureRow(_ torso: TorsoPose, height: Double, step: Double,
                            arms: [ArmSegment]) -> (Double?, Double?) {
        let length = torso.length
        let axis = torso.across
        let center = torso.hips + torso.up * (height * length)
        let candidates = [0, 0.07, -0.07, 0.14, -0.14].map { $0 * length }
        guard let offset = candidates.first(where: { (sample(center + axis * $0) ?? 0) >= 128 }) else {
            return (nil, nil)
        }
        let start = center + axis * offset
        let left = edge(from: start, direction: -axis, step: step, limit: length * 0.79, arms: arms)
        let right = edge(from: start, direction: axis, step: step, limit: length * 0.79, arms: arms)
        func radius(_ value: Double?, offset: Double) -> Double? {
            guard let value = value else { return nil }
            let scaled = (value + offset) / length
            return (0.07...0.72).contains(scaled) ? scaled : nil
        }
        return (radius(left, offset: -offset), radius(right, offset: offset))
    }

    private func edge(from center: SIMD2<Double>, direction: SIMD2<Double>, step: Double,
                      limit: Double, arms: [ArmSegment]) -> Double? {
        var firstOutside: Double?
        var distance = step
        while distance <= limit {
            let point = center + direction * distance
            guard let alpha = sample(point) else { return nil }
            if alpha < 128 {
                if let edge = firstOutside { return edge - step * 0.5 }
                firstOutside = distance
            } else {
                if arms.contains(where: { $0.distance(to: point) < $0.radius * 0.82 }) { return nil }
                firstOutside = nil
            }
            distance += step
        }
        return nil
    }

    private func sample(_ point: SIMD2<Double>) -> UInt8? {
        let y = 1 - point.y / aspect
        guard point.x >= 0, point.x < 1, y >= 0, y < 1 else { return nil }
        return bytes[Int(y * Double(height)) * rowBytes + Int(point.x * Double(width))]
    }
}
