import AVFoundation
import CoreImage

enum LidarDisplay: String, CaseIterable, Identifiable {
    case depth = "Depth"
    case overlay = "Overlay"

    var id: Self { self }
}

struct LidarSettings {
    static let ranges = [1, 3, 5]
    static let nearestDepth: Float = 0.20
    static let farthestDepth: Float = 5

    var display = LidarDisplay.overlay
    var range = 5
    var smooth = false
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
