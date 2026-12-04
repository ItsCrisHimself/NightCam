import AVFoundation
import CoreImage

enum LidarDisplay: String, CaseIterable, Identifiable {
    case depth = "Depth"
    case overlay = "Overlay"
    case lines = "Lines"
    case sweep = "Sweep"

    var id: Self { self }
    var isBodyEffect: Bool { self == .lines || self == .sweep }
}

struct LidarSettings {
    static let ranges = [1, 3, 5]
    static let nearestDepth: Float = 0.20
    static let farthestDepth: Float = 5

    var display = LidarDisplay.overlay
    var range = 5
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
                let score = Int(map.width) * Int(map.height) * 128 + videoScore
                candidates.append((video, depth, score))
            }
        }
        guard let selected = candidates.max(by: { $0.score < $1.score }) else { throw CameraFailure.lidarUnavailable }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = selected.video
        device.activeDepthDataFormat = selected.depth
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
    private static let heldFrames: UInt8 = 4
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

enum LidarRenderer {
    private static let kernel: CIColorKernel? = ImageKernels.library.flatMap {
        try? CIColorKernel(functionName: "lidarDepthView", fromMetalLibraryData: $0)
    }

    static var isAvailable: Bool { kernel != nil }

    static func render(_ depth: DepthFrame, video: CIImage, settings: LidarSettings,
                       readsDistance: Bool) -> (image: CIImage, reading: LidarReading)? {
        let width = depth.width
        let height = depth.height
        guard width > 0, height > 0, video.extent.width > 0, video.extent.height > 0 else { return nil }

        let stride = MemoryLayout<Float>.stride
        let far = Float(settings.range)
        let near = LidarSettings.nearestDepth
        let inverseSpan = 1 / (far - near)
        var distances = [Float]()
        var values = Data(count: width * height * stride)
        values.withUnsafeMutableBytes { bytes in
            let normalized = bytes.bindMemory(to: Float.self)
            depth.meters.withUnsafeBufferPointer { input in
                for row in 0..<height {
                    for column in 0..<width {
                        let meters = input[row * width + column]
                        let valid = meters > 0 && meters <= far
                        normalized[row * width + column] = valid ? 0.10 + 0.90 * max(0, (meters - near) * inverseSpan) : 0
                        if readsDistance, abs(row - height / 2) <= 2, abs(column - width / 2) <= 2, meters > 0 {
                            distances.append(meters)
                        }
                    }
                }
            }
        }

        let sensor = CIImage(bitmapData: values, bytesPerRow: width * stride,
                             size: CGSize(width: width, height: height), format: .Rf, colorSpace: nil)
        let bounds = video.extent
        let scaleX = bounds.width / sensor.extent.width
        let scaleY = bounds.height / sensor.extent.height
        let aligned = sensor.samplingNearest().transformed(by: CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY,
            tx: bounds.minX, ty: bounds.minY))
        guard let image = kernel?.apply(extent: bounds, arguments: [video, aligned, settings.display == .overlay ? 1.0 : 0.0]) else {
            return nil
        }
        let ordered = distances.sorted()
        let reading: LidarReading = ordered.count >= 3 ? .distance(ordered[ordered.count / 2]) : .noReturn
        return (image, reading)
    }
}

final class LidarBodyEffects {
    private static let kernel: CIColorKernel? = ImageKernels.library.flatMap {
        try? CIColorKernel(functionName: "lidarBodyEffect", fromMetalLibraryData: $0)
    }
    private static let histogramStep: Float = 0.02
    // A depth jump bigger than this between neighbors is an edge, not a surface.
    private static let edgeJump: Float = 0.15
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
                            let slopeX = Self.slope(center, before: meters[y * width + left], beforeGap: x - left,
                                                    after: meters[y * width + right], afterGap: right - x)
                            let slopeY = Self.slope(center, before: meters[above * width + x], beforeGap: y - above,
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
            let near = Self.percentile(0.04, histogram: histogram, count: count)
            let far = Self.percentile(0.96, histogram: histogram, count: count)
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

    /// Meters of depth change per depth sample, ignoring neighbors across an edge.
    private static func slope(_ center: Float, before: Float, beforeGap: Int, after: Float, afterGap: Int) -> Float {
        let hasBefore = beforeGap > 0 && before > 0 && abs(before - center) < edgeJump
        let hasAfter = afterGap > 0 && after > 0 && abs(after - center) < edgeJump
        if hasBefore, hasAfter { return (after - before) / Float(beforeGap + afterGap) }
        if hasBefore { return (center - before) / Float(beforeGap) }
        if hasAfter { return (after - center) / Float(afterGap) }
        return 0
    }

    private static func percentile(_ fraction: Double, histogram: [Int], count: Int) -> Float {
        let rank = Int(Double(count - 1) * fraction)
        var cumulative = 0
        for (bin, samples) in histogram.enumerated() {
            cumulative += samples
            if cumulative > rank { return (Float(bin) + 0.5) * histogramStep }
        }
        return LidarSettings.farthestDepth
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
