import CoreImage
import Vision
import simd

struct TorsoGeometry {
    // Distances are expressed in image widths so both axes have the same scale.
    let hips: SIMD2<Double>
    let shoulders: SIMD2<Double>
    let left: SIMD3<Double>
    let right: SIMD3<Double>
    let aspect: Double

    var subjectCenter: SIMD2<Double> {
        let center = (hips + shoulders) * 0.5
        return SIMD2(center.x, center.y / aspect)
    }

    func following(_ next: TorsoGeometry) -> TorsoGeometry {
        let movement = max(simd_distance(hips, next.hips), simd_distance(shoulders, next.shoulders))
        let length = simd_distance(next.hips, next.shoulders)
        let fraction = min(1, 0.34 + 3 * movement / length)
        return TorsoGeometry(hips: hips + (next.hips - hips) * fraction,
                             shoulders: shoulders + (next.shoulders - shoulders) * fraction,
                             left: left + (next.left - left) * fraction,
                             right: right + (next.right - right) * fraction,
                             aspect: next.aspect)
    }
}

final class TorsoDetector {
    private let pose = VNDetectHumanBodyPoseRequest()
    private let person = VNGeneratePersonSegmentationRequest()

    init(quality: VNGeneratePersonSegmentationRequest.QualityLevel) {
        person.qualityLevel = quality
        person.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    func detect(in handler: VNImageRequestHandler, aspect: Double, near preferred: SIMD2<Double>?) -> TorsoGeometry? {
        guard (try? handler.perform([pose])) != nil else { return nil }
        let poses = (pose.results ?? []).compactMap { TorsoPose($0, aspect: aspect) }
        let ordered = poses.filter { torso in
            guard let preferred = preferred else { return true }
            return simd_distance(torso.center, preferred) < 0.22
        }.sorted { $0.score(near: preferred) > $1.score(near: preferred) }
        guard !ordered.isEmpty, (try? handler.perform([person])) != nil,
              let mask = person.results?.first?.pixelBuffer else { return nil }
        guard CVPixelBufferLockBaseAddress(mask, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let buffer = PersonMask(mask, aspect: aspect) else { return nil }
        for torso in ordered {
            if let geometry = buffer.measure(torso) { return geometry }
        }
        return nil
    }
}

private struct TorsoPose {
    let hips: SIMD2<Double>
    let shoulders: SIMD2<Double>
    let aspect: Double

    var length: Double { simd_distance(hips, shoulders) }
    var up: SIMD2<Double> { (shoulders - hips) / length }
    var across: SIMD2<Double> { SIMD2(up.y, -up.x) }
    var center: SIMD2<Double> {
        let middle = (hips + shoulders) * 0.5
        return SIMD2(middle.x, middle.y / aspect)
    }

    init?(_ observation: VNHumanBodyPoseObservation, aspect: Double) {
        guard let joints = try? observation.recognizedPoints(.torso) else { return nil }
        func point(_ name: VNHumanBodyPoseObservation.JointName) -> SIMD2<Double>? {
            guard let joint = joints[name], joint.confidence >= 0.25 else { return nil }
            let x = Double(joint.location.x)
            let y = Double(joint.location.y)
            guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { return nil }
            return SIMD2(x, y * aspect)
        }

        let leftShoulder = point(.leftShoulder)
        let rightShoulder = point(.rightShoulder)
        let leftHip = point(.leftHip)
        let rightHip = point(.rightHip)
        let shoulders = Self.midpoint(leftShoulder, rightShoulder) ?? point(.neck)
            ?? leftShoulder ?? rightShoulder
        let hips = Self.midpoint(leftHip, rightHip) ?? point(.root) ?? leftHip ?? rightHip
        guard let hips = hips, let shoulders = shoulders else { return nil }

        let delta = shoulders - hips
        let length = simd_length(delta)
        guard length > 0.12 * min(1, aspect), delta.y > 0.45 * length else { return nil }
        self.hips = hips
        self.shoulders = shoulders
        self.aspect = aspect
    }

    func score(near preferred: SIMD2<Double>?) -> Double {
        if let preferred = preferred { return -simd_distance(center, preferred) }
        return length / (1 + 2 * abs(center.x - 0.5))
    }

    private static func midpoint(_ a: SIMD2<Double>?, _ b: SIMD2<Double>?) -> SIMD2<Double>? {
        guard let a = a, let b = b else { return nil }
        return (a + b) * 0.5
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

    func measure(_ torso: TorsoPose) -> TorsoGeometry? {
        let length = torso.length
        let across = torso.across
        let step = max(1.25 / Double(width), length / 64)
        var left = SIMD3<Double>.zero
        var right = SIMD3<Double>.zero
        for (index, height) in [0.19, 0.37, 0.55].enumerated() {
            var widths = [SIMD2<Double>]()
            for row in [height - 0.024, height, height + 0.024] {
                let center = torso.hips + torso.up * (row * length)
                guard let alpha = sample(center), alpha >= 128,
                      let a = edge(from: center, direction: -across, step: step, limit: length * 0.88),
                      let b = edge(from: center, direction: across, step: step, limit: length * 0.88),
                      min(a, b) >= step * 2, a + b >= length * 0.24, a + b <= length * 1.38 else { continue }
                widths.append(SIMD2(a, b))
            }
            guard widths.count >= 2 else { return nil }
            let middle = widths.sorted { $0.x + $0.y < $1.x + $1.y }[widths.count / 2]
            left[index] = middle.x
            right[index] = middle.y
        }
        return TorsoGeometry(hips: torso.hips, shoulders: torso.shoulders, left: left, right: right, aspect: aspect)
    }

    private func edge(from center: SIMD2<Double>, direction: SIMD2<Double>, step: Double, limit: Double) -> Double? {
        var firstOutside: Double?
        var distance = step
        while distance <= limit {
            guard let alpha = sample(center + direction * distance) else { return nil }
            if alpha < 128 {
                if let edge = firstOutside { return edge - step * 0.5 }
                firstOutside = distance
            } else {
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
