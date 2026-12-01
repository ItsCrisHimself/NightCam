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
    var effectOpacity = 0.55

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

enum LidarRenderer {
    private static let kernel: CIColorKernel? = ImageKernels.library.flatMap {
        try? CIColorKernel(functionName: "lidarDepthView", fromMetalLibraryData: $0)
    }

    static var isAvailable: Bool { kernel != nil }

    static func render(_ depth: AVDepthData, video: CIImage, settings: LidarSettings,
                       readsDistance: Bool) -> (image: CIImage, reading: LidarReading)? {
        let floatDepth = depth.depthDataType == kCVPixelFormatType_DepthFloat32
            ? depth : depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let map = floatDepth.depthDataMap
        let width = CVPixelBufferGetWidth(map)
        let height = CVPixelBufferGetHeight(map)
        guard width > 0, height > 0, video.extent.width > 0, video.extent.height > 0,
              CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }

        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        let stride = MemoryLayout<Float>.stride
        let far = Float(settings.range)
        let near = LidarSettings.nearestDepth
        let inverseSpan = 1 / (far - near)
        var distances = [Float]()
        var values = Data(count: width * height * stride)
        values.withUnsafeMutableBytes { bytes in
            let normalized = bytes.bindMemory(to: Float.self)
            for row in 0..<height {
                let input = base.advanced(by: row * rowBytes).assumingMemoryBound(to: Float.self)
                for column in 0..<width {
                    let meters = input[column]
                    let valid = meters.isFinite && meters > 0 && meters <= far
                    normalized[row * width + column] = valid ? 0.10 + 0.90 * max(0, (meters - near) * inverseSpan) : 0
                    if readsDistance, abs(row - height / 2) <= 2, abs(column - width / 2) <= 2,
                       meters.isFinite, meters > 0, meters <= LidarSettings.farthestDepth {
                        distances.append(meters)
                    }
                }
            }
        }

        let sensor = CIImage(bitmapData: values, bytesPerRow: width * stride,
                             size: CGSize(width: width, height: height), format: .Rf, colorSpace: nil)
        let portrait = width > height ? sensor.oriented(.right) : sensor
        let bounds = video.extent
        let scaleX = bounds.width / portrait.extent.width
        let scaleY = bounds.height / portrait.extent.height
        let aligned = portrait.samplingNearest().transformed(by: CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY,
            tx: bounds.minX - portrait.extent.minX * scaleX, ty: bounds.minY - portrait.extent.minY * scaleY))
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
    private var sweepSpan: (near: Float, far: Float)?
    private var sweepPhase: Float = 0
    private var lastSweepTime: Double?

    func reset() {
        sweepSpan = nil
        sweepPhase = 0
        lastSweepTime = nil
    }

    func render(_ depth: AVDepthData, video: CIImage, person: PersonMatteFrame?, settings: LidarSettings,
                at time: Double) -> CIImage {
        guard settings.effectOpacity > 0, let person = person, let kernel = Self.kernel else { return video }
        let rawMap = depth.depthDataMap
        let upright = CVPixelBufferGetWidth(rawMap) > CVPixelBufferGetHeight(rawMap)
            ? depth.applyingExifOrientation(.right) : depth
        let floatDepth = upright.depthDataType == kCVPixelFormatType_DepthFloat32
            ? upright : upright.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let map = floatDepth.depthDataMap
        let width = CVPixelBufferGetWidth(map)
        let height = CVPixelBufferGetHeight(map)
        let sampleStride = MemoryLayout<Float>.stride * 4
        guard width > 0, height > 0, CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return video }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return video }

        let depthStride = CVPixelBufferGetBytesPerRow(map)
        let sensorLimit = LidarSettings.farthestDepth
        let needsSpan = settings.display == .sweep
        var histogram = [Int](repeating: 0, count: Int(sensorLimit / Self.histogramStep) + 1)
        var count = 0
        let encoded = person.withSamples { matte, matteWidth, matteHeight, matteStride in
            var values = Data(count: width * height * sampleStride)
            values.withUnsafeMutableBytes { bytes in
                let output = bytes.bindMemory(to: Float.self)
                for y in 0..<height {
                    let row = base.advanced(by: y * depthStride).assumingMemoryBound(to: Float.self)
                    let matteRow = matte.advanced(by: ((2 * y + 1) * matteHeight / (2 * height)) * matteStride)
                    for x in 0..<width {
                        let index = (y * width + x) * 4
                        output[index + 3] = 1
                        let confidence = matteRow[(2 * x + 1) * matteWidth / (2 * width)]
                        let meters = row[x]
                        guard confidence >= 108, meters.isFinite, meters > 0, meters <= sensorLimit else { continue }
                        // Interpolate depth and validity together so missing returns stay clear.
                        output[index] = meters / sensorLimit
                        output[index + 1] = 1
                        if needsSpan, confidence >= 180 {
                            histogram[Int(meters / Self.histogramStep)] += 1
                            count += 1
                        }
                    }
                }
            }
            return values
        }
        guard let encoded = encoded else { return video }

        let controls: CIVector
        if needsSpan {
            guard count >= 12 else { reset(); return video }
            let near = Self.percentile(0.04, histogram: histogram, count: count)
            let far = Self.percentile(0.96, histogram: histogram, count: count)
            let halfWidth = Float(0.013 + settings.sweepWidth * 0.068)
            let plane = sweepDepth(near: near, far: far, pad: halfWidth, speed: settings.sweepSpeed, at: time)
            controls = CIVector(x: 1, y: CGFloat(plane), z: CGFloat(halfWidth), w: CGFloat(settings.effectOpacity))
        } else {
            let spacing = 0.035 + settings.lineSpacing * 0.135
            let halfWidth = 0.0015 + spacing * (0.023 + settings.lineThickness * 0.16)
            controls = CIVector(x: 0, y: CGFloat(spacing), z: CGFloat(halfWidth), w: CGFloat(settings.effectOpacity))
        }
        let sensor = CIImage(bitmapData: encoded, bytesPerRow: width * sampleStride,
                             size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: nil)
        let extent = video.extent
        let aligned = sensor.clampedToExtent().transformed(by: CGAffineTransform(
            a: extent.width / CGFloat(width), b: 0, c: 0, d: extent.height / CGFloat(height),
            tx: extent.minX, ty: extent.minY)).cropped(to: extent)
        return kernel.apply(extent: extent, arguments: [video, aligned, person.image, controls, Double(sensorLimit)]) ?? video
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
