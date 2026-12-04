import AVFoundation
import CoreImage

enum LidarDisplay: String, CaseIterable, Identifiable {
    case depth = "Depth"
    case overlay = "Overlay"
    case lines = "Lines"
    case sweep = "Sweep"
    case xray = "X-Ray"
    case red = "Red"

    var id: Self { self }
    var isBodyEffect: Bool { self == .lines || self == .sweep }
    /// Drawn from depth alone, so they work in a dark room where the camera sees nothing.
    var isDepthOnly: Bool { self == .xray || self == .red }
}

struct LidarSettings {
    /// Color ranges in meters. Zero means Auto: colors stretch across whatever is in view.
    static let ranges = [0, 1, 3, 5]
    static let nearestDepth: Float = 0.20
    static let farthestDepth: Float = 5

    var display = LidarDisplay.depth
    var range = 0
    var relief = 0.4
    var smoothing = 0.5
    var detail = 0.4
    var smooth = false
    var lineSpacing = 0.35
    var lineThickness = 0.30
    var sweepSpeed = 0.40
    var sweepWidth = 0.33
    var effectOpacity = 0.65

    var filtersDepth: Bool { smooth || display.isBodyEffect }
}

enum LidarReading: Equatable {
    case waiting, noReturn, distance(Float)
}

enum LidarFormats {
    static func configure(_ device: AVCaptureDevice) throws {
        let rear = device.position == .back
        var candidates = [(video: AVCaptureDevice.Format, depth: AVCaptureDevice.Format, score: Int)]()
        for video in device.formats {
            let dimensions = CMVideoFormatDescriptionGetDimensions(video.formatDescription)
            let color = CMFormatDescriptionGetMediaSubType(video.formatDescription)
            let supportsThirtyFPS = video.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
            let videoScore = (dimensions.width == 1920 ? 64 : dimensions.width < 1920 ? 32 : 0)
                + (color == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 16 : 0)
                + (!video.isVideoBinned ? 8 : 0) + (supportsThirtyFPS ? 4 : 0)
            for depth in video.supportedDepthDataFormats {
                let type = CMFormatDescriptionGetMediaSubType(depth.formatDescription)
                guard type == kCVPixelFormatType_DepthFloat16 || type == kCVPixelFormatType_DepthFloat32 else { continue }
                let map = CMVideoFormatDescriptionGetDimensions(depth.formatDescription)
                let pixels = Int(map.width) * Int(map.height)
                let score: Int
                if rear {
                    // The rear LiDAR's depth is worked out together with the color camera. A large
                    // color format starves that work and depth only arrives every few seconds, so the
                    // color format is chosen first, as in Apple's LiDAR sample, then the densest depth
                    // that streams at video speed.
                    let streams = depth.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 24 }
                    score = (streams ? 1_000_000_000 : 0) + videoScore * 1_000_000 + pixels
                } else {
                    // The front TrueDepth camera keeps its densest depth map.
                    score = pixels * 128 + videoScore
                }
                candidates.append((video, depth, score))
            }
        }
        guard let selected = candidates.max(by: { $0.score < $1.score }) else { throw CameraFailure.lidarUnavailable }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = selected.video
        device.activeDepthDataFormat = selected.depth
        // Faster than 30 fps only adds load that delays depth.
        if rear, selected.video.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        }
    }
}

/// Upright depth in meters, row-major. Zero marks pixels with no return.
struct DepthFrame {
    let meters: [Float]
    let width: Int
    let height: Int
}

/// Steadies depth between frames. Small changes are treated as sensor noise and eased in;
/// larger changes are real movement and pass straight through, so the overlay doesn't lag behind you.
final class DepthSmoother {
    private static let easing: Float = 0.3
    // Only one missed reading is bridged; holding more leaves a ghost where you just were.
    private static let heldFrames: UInt8 = 1
    private var meters = [Float]()
    private var misses = [UInt8]()
    private var width = 0
    private var height = 0

    func reset() {
        meters = []
        misses = []
        width = 0
        height = 0
    }

    func update(_ depth: AVDepthData) -> DepthFrame? {
        let rawMap = depth.depthDataMap
        let upright = CVPixelBufferGetWidth(rawMap) > CVPixelBufferGetHeight(rawMap)
            ? depth.applyingExifOrientation(.right) : depth
        let floatDepth = upright.depthDataType == kCVPixelFormatType_DepthFloat32
            ? upright : upright.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let map = floatDepth.depthDataMap
        let mapWidth = CVPixelBufferGetWidth(map)
        let mapHeight = CVPixelBufferGetHeight(map)
        guard mapWidth > 0, mapHeight > 0, CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }

        if mapWidth != width || mapHeight != height {
            width = mapWidth
            height = mapHeight
            meters = [Float](repeating: 0, count: width * height)
            misses = [UInt8](repeating: Self.heldFrames, count: width * height)
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        let limit = LidarSettings.farthestDepth
        let columns = width
        meters.withUnsafeMutableBufferPointer { smoothed in
            misses.withUnsafeMutableBufferPointer { missed in
                for y in 0..<mapHeight {
                    let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float.self)
                    for x in 0..<columns {
                        let index = y * columns + x
                        let reading = row[x]
                        let previous = smoothed[index]
                        if reading.isFinite, reading > 0, reading <= limit {
                            missed[index] = 0
                            guard previous > 0 else {
                                smoothed[index] = reading
                                continue
                            }
                            let change = reading - previous
                            let noise = max(Float(0.03), previous * 0.025)
                            smoothed[index] = abs(change) > noise ? reading : previous + change * Self.easing
                        } else if missed[index] < Self.heldFrames {
                            missed[index] += 1
                        } else {
                            smoothed[index] = 0
                        }
                    }
                }
            }
        }
        return DepthFrame(meters: meters, width: width, height: height)
    }
}

enum DepthMath {
    // A depth jump bigger than this between neighbors is an edge, not a surface.
    static let edgeJump: Float = 0.15

    /// Meters of depth change per depth sample, ignoring neighbors across an edge.
    static func slope(_ center: Float, before: Float, beforeGap: Int, after: Float, afterGap: Int) -> Float {
        let hasBefore = beforeGap > 0 && before > 0 && abs(before - center) < edgeJump
        let hasAfter = afterGap > 0 && after > 0 && abs(after - center) < edgeJump
        if hasBefore, hasAfter { return (after - before) / Float(beforeGap + afterGap) }
        if hasBefore { return (center - before) / Float(beforeGap) }
        if hasAfter { return (after - center) / Float(afterGap) }
        return 0
    }

    static func percentile(_ fraction: Double, histogram: [Int], count: Int, step: Float) -> Float {
        let rank = Int(Double(count - 1) * fraction)
        var cumulative = 0
        for (bin, samples) in histogram.enumerated() {
            cumulative += samples
            if cumulative > rank { return (Float(bin) + 0.5) * step }
        }
        return LidarSettings.farthestDepth
    }
}

/// Depth and Overlay views: distance colors, lit like a 3D surface so shape reads at any distance.
final class LidarDepthView {
    private static let kernel: CIColorKernel? = ImageKernels.library.flatMap {
        try? CIColorKernel(functionName: "lidarDepthView", fromMetalLibraryData: $0)
    }
    private static let xrayKernel: CIColorKernel? = ImageKernels.library.flatMap {
        try? CIColorKernel(functionName: "lidarXRayView", fromMetalLibraryData: $0)
    }
    private static let redKernel: CIColorKernel? = ImageKernels.library.flatMap {
        try? CIColorKernel(functionName: "lidarRedView", fromMetalLibraryData: $0)
    }
    private static let histogramStep: Float = 0.01
    private var span: (near: Float, far: Float)?
    private var lastTime: Double?
    private var weighted = [Float]()
    private var weights = [Float]()
    private var scratch = [Float]()

    static var isAvailable: Bool { kernel != nil }

    func reset() {
        span = nil
        lastTime = nil
    }

    func render(_ depth: DepthFrame, video: CIImage, settings: LidarSettings, readsDistance: Bool,
                at time: Double) -> (image: CIImage, reading: LidarReading)? {
        let width = depth.width
        let height = depth.height
        let count = width * height
        guard width > 0, height > 0, video.extent.width > 0, video.extent.height > 0,
              let kernel = Self.kernel else { return nil }

        let fixedRange = settings.range > 0
        let (near, far) = colorSpan(depth, settings: settings, at: time)
        let inverseSpan = 1 / max(far - near, 0.05)
        // 1.0 is true-to-life shading; higher exaggerates shape.
        let relief = Float(0.35 + settings.relief * 1.6)
        // Rows run downward, so up is negative y. Depth and Overlay are lit from the upper left;
        // Red is lit from below, like a flashlight under the chin.
        let xray = settings.display == .xray
        let fromBelow = settings.display == .red
        let lightDirection: (x: Float, y: Float) = fromBelow ? (0.2, 0.8) : (-0.45, -0.6)
        let lightLength = (lightDirection.x * lightDirection.x + lightDirection.y * lightDirection.y + 1).squareRoot()
        let lightX = lightDirection.x / lightLength
        let lightY = lightDirection.y / lightLength
        let lightZ: Float = -1 / lightLength

        // Smooth the surface before lighting it. The sensors' depth has a fine ripple that
        // shading would otherwise turn into a water-like pattern. Radius scales with resolution.
        let radius = max(1, Int(((1 + settings.smoothing * 5) * Double(width) / 480).rounded()))
        if weighted.count != count {
            weighted = [Float](repeating: 0, count: count)
            weights = [Float](repeating: 0, count: count)
            scratch = [Float](repeating: 0, count: count)
        }
        depth.meters.withUnsafeBufferPointer { meters in
            weighted.withUnsafeMutableBufferPointer { sums in
                weights.withUnsafeMutableBufferPointer { totals in
                    for index in 0..<count {
                        let value = meters[index]
                        sums[index] = value
                        totals[index] = value > 0 ? 1 : 0
                    }
                }
            }
        }
        for _ in 0..<2 {
            Self.boxBlur(&weighted, scratch: &scratch, width: width, height: height, radius: radius)
            Self.boxBlur(&weights, scratch: &scratch, width: width, height: height, radius: radius)
        }

        let sampleStride = MemoryLayout<Float>.stride * 4
        var distances = [Float]()
        var values = Data(count: count * sampleStride)
        values.withUnsafeMutableBytes { bytes in
            let output = bytes.bindMemory(to: Float.self)
            depth.meters.withUnsafeBufferPointer { meters in
                weighted.withUnsafeMutableBufferPointer { sums in
                    weights.withUnsafeBufferPointer { totals in
                        // Turn the sums into a smoothed surface, keeping raw depth where smoothing
                        // would blur across an edge (a face against a wall).
                        for index in 0..<count {
                            let raw = meters[index]
                            guard raw > 0 else { sums[index] = 0; continue }
                            let smooth = totals[index] > 0.05 ? sums[index] / totals[index] : raw
                            sums[index] = abs(smooth - raw) < max(Float(0.012), raw * 0.035) ? smooth : raw
                        }
                    }
                    let surface = UnsafeBufferPointer(sums)
                    for y in 0..<height {
                        let above = max(y - 2, 0)
                        let below = min(y + 2, height - 1)
                        let up = max(y - 1, 0)
                        let down = min(y + 1, height - 1)
                        for x in 0..<width {
                            let index = (y * width + x) * 4
                            output[index + 3] = 1
                            let center = meters[y * width + x]
                            guard center > 0 else { continue }
                            if readsDistance, abs(y - height / 2) <= 2, abs(x - width / 2) <= 2 { distances.append(center) }
                            if fixedRange, center > far { continue }
                            let level = surface[y * width + x]
                            let left = max(x - 2, 0)
                            let right = min(x + 2, width - 1)
                            let slopeX = DepthMath.slope(level, before: surface[y * width + left], beforeGap: x - left,
                                                         after: surface[y * width + right], afterGap: right - x)
                            let slopeY = DepthMath.slope(level, before: surface[above * width + x], beforeGap: y - above,
                                                         after: surface[below * width + x], afterGap: below - y)
                            // One depth sample covers roughly distance / width meters across the frame.
                            let footprint = level / Float(width)
                            let gradientX = slopeX / footprint * relief
                            let gradientY = slopeY / footprint * relief
                            let length = (gradientX * gradientX + gradientY * gradientY + 1).squareRoot()
                            var light: Float
                            if xray {
                                // X-Ray glows where the surface turns away from the camera, like the
                                // edges of a body on an X-ray film.
                                light = 1 - 1 / length
                            } else {
                                let facing = (gradientX * lightX + gradientY * lightY - lightZ) / length
                                // Wrapped lighting: surfaces turned away fade to shadow instead of going black.
                                light = min(1, max(0, (facing + 0.35) / 1.35))
                            }
                            // The near side of a depth edge, such as fingers against a wall: outlined dark,
                            // or glowing in X-Ray.
                            let jump = max(Float(0.04), center * 0.04)
                            if meters[y * width + max(x - 1, 0)] - center > jump
                                || meters[y * width + min(x + 1, width - 1)] - center > jump
                                || meters[up * width + x] - center > jump || meters[down * width + x] - center > jump {
                                light = xray ? 1 : light * 0.3
                            }
                            output[index] = min(1, max(0, (center - near) * inverseSpan))
                            output[index + 1] = 1
                            output[index + 2] = light
                        }
                    }
                }
            }
        }

        let sensor = CIImage(bitmapData: values, bytesPerRow: width * sampleStride,
                             size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: nil)
        let bounds = video.extent
        let toScreen = CGAffineTransform(a: bounds.width / CGFloat(width), b: 0, c: 0, d: bounds.height / CGFloat(height),
                                         tx: bounds.minX, ty: bounds.minY)
        let aligned = sensor.clampedToExtent().transformed(by: toScreen).cropped(to: bounds)
        let ordered = distances.sorted()
        let reading: LidarReading = ordered.count >= 3 ? .distance(ordered[ordered.count / 2]) : .noReturn
        if settings.display.isDepthOnly {
            guard let scary = (xray ? Self.xrayKernel : Self.redKernel) else { return nil }
            // A soft glow around near shapes, blurred at depth resolution where it's cheap.
            let glow = sensor.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: Double(width) / 48])
                .transformed(by: toScreen).cropped(to: bounds)
            guard let image = scary.apply(extent: bounds, arguments: [aligned, glow]) else { return nil }
            return (image, reading)
        }
        // Fine texture comes from the camera: the depth sensors can't resolve skin-level detail.
        let reduction = min(1, 360 / max(bounds.width, bounds.height))
        let blurred = video.transformed(by: CGAffineTransform(scaleX: reduction, y: reduction))
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2.5])
            .transformed(by: CGAffineTransform(scaleX: 1 / reduction, y: 1 / reduction))
            .cropped(to: bounds)
        let options = CIVector(x: settings.display == .overlay ? 1 : 0, y: CGFloat(settings.detail), z: 0, w: 0)
        guard let image = kernel.apply(extent: bounds, arguments: [video, aligned, blurred, options]) else {
            return nil
        }
        return (image, reading)
    }

    /// Box blur in place (horizontal, then vertical). Values outside the frame count as zero,
    /// which the matching blur of the weights cancels out.
    private static func boxBlur(_ values: inout [Float], scratch: inout [Float], width: Int, height: Int, radius: Int) {
        values.withUnsafeMutableBufferPointer { data in
            scratch.withUnsafeMutableBufferPointer { temp in
                for y in 0..<height {
                    let row = y * width
                    var sum: Float = 0
                    for x in 0..<min(radius, width) { sum += data[row + x] }
                    for x in 0..<width {
                        if x + radius < width { sum += data[row + x + radius] }
                        if x - radius - 1 >= 0 { sum -= data[row + x - radius - 1] }
                        temp[row + x] = sum
                    }
                }
                for x in 0..<width {
                    var sum: Float = 0
                    for y in 0..<min(radius, height) { sum += temp[y * width + x] }
                    for y in 0..<height {
                        if y + radius < height { sum += temp[(y + radius) * width + x] }
                        if y - radius - 1 >= 0 { sum -= temp[(y - radius - 1) * width + x] }
                        data[y * width + x] = sum
                    }
                }
            }
        }
    }

    private func colorSpan(_ depth: DepthFrame, settings: LidarSettings, at time: Double) -> (Float, Float) {
        guard settings.range == 0 else { return (LidarSettings.nearestDepth, Float(settings.range)) }
        let step = Self.histogramStep
        var histogram = [Int](repeating: 0, count: Int(LidarSettings.farthestDepth / step) + 1)
        var count = 0
        depth.meters.withUnsafeBufferPointer { meters in
            var index = 0
            while index < meters.count {
                let value = meters[index]
                if value > 0 {
                    histogram[min(Int(value / step), histogram.count - 1)] += 1
                    count += 1
                }
                index += 3
            }
        }
        guard count >= 20 else { return span ?? (LidarSettings.nearestDepth, LidarSettings.farthestDepth) }
        let near = DepthMath.percentile(0.02, histogram: histogram, count: count, step: step)
        let far = max(DepthMath.percentile(0.98, histogram: histogram, count: count, step: step), near + 0.15)
        let elapsed = min(0.2, max(0, time - (lastTime ?? time)))
        lastTime = time
        // Ease the range so colors don't pump when something moves through the frame.
        let blend: Float = span == nil ? 1 : Float(1 - exp(-elapsed / 0.35))
        let previous = span ?? (near: near, far: far)
        let eased = (near: previous.near + (near - previous.near) * blend, far: previous.far + (far - previous.far) * blend)
        span = eased
        return (eased.near, eased.far)
    }
}

final class LidarBodyEffects {
    private static let kernel: CIColorKernel? = ImageKernels.library.flatMap {
        try? CIColorKernel(functionName: "lidarBodyEffect", fromMetalLibraryData: $0)
    }
    private static let histogramStep: Float = 0.02
    private var sweepSpan: (near: Float, far: Float)?
    private var sweepPhase: Float = 0
    private var lastSweepTime: Double?

    func reset() {
        sweepSpan = nil
        sweepPhase = 0
        lastSweepTime = nil
    }

    func render(_ depth: DepthFrame, video: CIImage, person: PersonMatteFrame?, settings: LidarSettings,
                at time: Double) -> CIImage {
        guard settings.effectOpacity > 0, let person = person, let kernel = Self.kernel else { return video }
        let width = depth.width
        let height = depth.height
        let sampleStride = MemoryLayout<Float>.stride * 4
        guard width > 0, height > 0 else { return video }

        let sensorLimit = LidarSettings.farthestDepth
        let needsSpan = settings.display == .sweep
        var histogram = [Int](repeating: 0, count: Int(sensorLimit / Self.histogramStep) + 1)
        var count = 0
        let encoded = person.withSamples { matte, matteWidth, matteHeight, matteStride in
            var values = Data(count: width * height * sampleStride)
            values.withUnsafeMutableBytes { bytes in
                let output = bytes.bindMemory(to: Float.self)
                depth.meters.withUnsafeBufferPointer { meters in
                    for y in 0..<height {
                        let matteRow = matte.advanced(by: ((2 * y + 1) * matteHeight / (2 * height)) * matteStride)
                        let above = max(y - 2, 0)
                        let below = min(y + 2, height - 1)
                        for x in 0..<width {
                            let index = (y * width + x) * 4
                            output[index + 3] = 1
                            let confidence = matteRow[(2 * x + 1) * matteWidth / (2 * width)]
                            let center = meters[y * width + x]
                            guard confidence >= 108, center > 0 else { continue }
                            let left = max(x - 2, 0)
                            let right = min(x + 2, width - 1)
                            let slopeX = DepthMath.slope(center, before: meters[y * width + left], beforeGap: x - left,
                                                    after: meters[y * width + right], afterGap: right - x)
                            let slopeY = DepthMath.slope(center, before: meters[above * width + x], beforeGap: y - above,
                                                    after: meters[below * width + x], afterGap: below - y)
                            // Depth and validity are interpolated together so missing returns stay clear.
                            output[index] = center / sensorLimit
                            output[index + 1] = 1
                            output[index + 2] = (slopeX * slopeX + slopeY * slopeY).squareRoot()
                            if needsSpan, confidence >= 180 {
                                histogram[min(Int(center / Self.histogramStep), histogram.count - 1)] += 1
                                count += 1
                            }
                        }
                    }
                }
            }
            return values
        }
        guard let encoded = encoded else { return video }

        let extent = video.extent
        let pixelsPerSample = extent.width / CGFloat(width)
        let lineHalfWidth = (1.1 + settings.lineThickness * 4.2) * max(1, Double(extent.width) / 1080)
        let controls: CIVector
        if needsSpan {
            guard count >= 12 else { reset(); return video }
            let near = DepthMath.percentile(0.04, histogram: histogram, count: count, step: Self.histogramStep)
            let far = DepthMath.percentile(0.96, histogram: histogram, count: count, step: Self.histogramStep)
            let halfWidth = Float(0.013 + settings.sweepWidth * 0.068)
            let plane = sweepDepth(near: near, far: far, pad: halfWidth, speed: settings.sweepSpeed, at: time)
            controls = CIVector(x: 1, y: CGFloat(plane), z: CGFloat(halfWidth), w: CGFloat(settings.effectOpacity))
        } else {
            let spacing = 0.012 + pow(settings.lineSpacing, 1.5) * 0.15
            controls = CIVector(x: 0, y: CGFloat(spacing), z: 0, w: CGFloat(settings.effectOpacity))
        }
        let shape = CIVector(x: CGFloat(sensorLimit), y: pixelsPerSample, z: CGFloat(lineHalfWidth), w: 0)
        let sensor = CIImage(bitmapData: encoded, bytesPerRow: width * sampleStride,
                             size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: nil)
        let aligned = sensor.clampedToExtent().transformed(by: CGAffineTransform(
            a: extent.width / CGFloat(width), b: 0, c: 0, d: extent.height / CGFloat(height),
            tx: extent.minX, ty: extent.minY)).cropped(to: extent)
        return kernel.apply(extent: extent, arguments: [video, aligned, person.image, controls, shape]) ?? video
    }


    private func sweepDepth(near: Float, far: Float, pad: Float, speed: Double, at time: Double) -> Float {
        let elapsed = min(0.15, max(0, time - (lastSweepTime ?? time)))
        lastSweepTime = time
        let cutoff = Float(1 - exp(-elapsed / 0.18))
        let previous = sweepSpan ?? (near: near, far: far)
        let lower = previous.near + (near - previous.near) * cutoff
        let upper = previous.far + (far - previous.far) * cutoff
        sweepSpan = (lower, upper)
        sweepPhase = (sweepPhase + Float(elapsed / (4.1 - 3.05 * speed))).truncatingRemainder(dividingBy: 1)
        return lower - pad + (max(upper - lower, 0.04) + 2 * pad) * sweepPhase
    }
}
