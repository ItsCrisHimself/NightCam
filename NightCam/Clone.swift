import AVFoundation
import CoreImage
import CoreMotion

/// Which way the phone's top points. The screen stays in portrait, so in Video a sideways phone gets
/// its frames turned upright for body effects, the clone and the saved file, then turned back to show.
enum DeviceTurn: Equatable {
    case portrait, topLeft, topRight

    var isSideways: Bool { self != .portrait }

    /// Turns a camera frame, as the portrait screen shows it, so the room is the right way up.
    func upright(_ image: CIImage) -> CIImage {
        switch self {
        case .portrait: return image
        case .topLeft: return Self.quarterTurn(image, clockwise: false)
        case .topRight: return Self.quarterTurn(image, clockwise: true)
        }
    }

    /// Turns an upright frame back to how the portrait screen shows it.
    func onScreen(_ image: CIImage) -> CIImage {
        switch self {
        case .portrait: return image
        case .topLeft: return Self.quarterTurn(image, clockwise: true)
        case .topRight: return Self.quarterTurn(image, clockwise: false)
        }
    }

    // Exact quarter turns that keep whole-pixel bounds starting at the origin.
    private static func quarterTurn(_ image: CIImage, clockwise: Bool) -> CIImage {
        let extent = image.extent
        let atOrigin = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let turn = clockwise
            ? CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: extent.width)
            : CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: extent.height, ty: 0)
        return atOrigin.transformed(by: turn)
    }
}

/// Reads which way the phone stands from gravity, so it works even with rotation lock on.
final class TiltWatcher {
    private let motion = CMMotionManager()
    private(set) var turn = DeviceTurn.portrait
    var onChange: ((DeviceTurn) -> Void)?

    func start() {
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        motion.accelerometerUpdateInterval = 0.2
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self = self, let gravity = data?.acceleration else { return }
            // Flat on a table or near 45 degrees keeps the current turn.
            var next = self.turn
            if abs(gravity.x) > 0.55, abs(gravity.x) > abs(gravity.y) + 0.25 {
                next = gravity.x < 0 ? .topLeft : .topRight
            } else if abs(gravity.y) > 0.55, abs(gravity.y) > abs(gravity.x) + 0.25 {
                next = .portrait
            }
            guard next != self.turn else { return }
            self.turn = next
            self.onChange?(next)
        }
    }
}

struct CloneSettings: Equatable {
    static let lengths = [15, 30, 60]
    static let delays = [5, 10, 15]

    /// Seconds of you recorded as the clone.
    var length = 30
    /// Seconds to walk into place before the clone or a recording with it starts.
    var delay = 10
}

enum CloneStatus: Equatable {
    case none
    case countdown(Int)
    case capturing(Int)
    case saving
    case ready
    case recordCountdown(Int)

    var isBusy: Bool {
        switch self {
        case .countdown, .capturing, .saving, .recordCountdown: return true
        case .none, .ready: return false
        }
    }
}

enum CloneKernels {
    private static let cutoutKernel = makeKernel("cloneCutout")
    private static let compositeKernel = makeKernel("cloneComposite")
    private static let matteKernel = makeKernel("cloneMatte")

    static var isAvailable: Bool { cutoutKernel != nil && compositeKernel != nil && matteKernel != nil }

    /// Just you, with the person matte as transparency, before any filter.
    static func cutout(_ image: CIImage, matte: PersonMatteFrame) -> CIImage? {
        cutoutKernel?.apply(extent: image.extent, arguments: [image, matte.image])
    }

    /// Places the clone in the live room, behind the live you wherever you overlap.
    static func composite(_ live: CIImage, clone: CIImage, liveMatte: PersonMatteFrame?) -> CIImage? {
        let extent = live.extent
        let front = liveMatte?.image ?? CIImage(color: .black).cropped(to: extent)
        return compositeKernel?.apply(extent: extent, arguments: [live, clone, front])
    }

    /// A matte covering both of you, so body filters treat the clone like the live you.
    static func bothPeople(_ matte: PersonMatteFrame, clone: CIImage) -> PersonMatteFrame {
        guard let image = matteKernel?.apply(extent: matte.image.extent, arguments: [matte.image, clone]) else {
            return matte
        }
        return PersonMatteFrame(image: image, pixels: matte.pixels)
    }

    private static func makeKernel(_ name: String) -> CIColorKernel? {
        guard let library = ImageKernels.library else { return nil }
        return try? CIColorKernel(functionName: name, fromMetalLibraryData: library)
    }
}

struct CloneClip {
    let url: URL
    let size: CGSize
    let duration: Double
    /// Where the clip best matches its first frame, so the preview loop blends back to the start there.
    let loopEnd: Double
}

/// Records the clone as HEVC with transparency, so a long clip stays small.
final class CloneWriter {
    private let url: URL
    private let size: CGSize
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var start: CMTime?
    private var last = CMTime.invalid
    private var duration = 0.0
    private var shapes = [(time: Double, cells: [UInt8])]()

    init(size: CGSize) throws {
        self.size = size
        url = CaptureMedia.temporaryFile(extension: "mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let basic: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevcWithAlpha,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height)
        ]
        // Tagging the colors keeps the clone's brightness matched to the live picture on playback.
        var tagged = basic
        tagged[AVVideoColorPropertiesKey] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ]
        let settings = writer.canApply(outputSettings: tagged, forMediaType: .video) ? tagged : basic
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw CameraFailure.cloneFailed }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        guard writer.canAdd(input) else { throw CameraFailure.cloneFailed }
        writer.add(input)
        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: url)
            throw writer.error ?? CameraFailure.cloneFailed
        }
        writer.startSession(atSourceTime: .zero)
    }

    /// A coarse outline of the matte, used to find the best loop point.
    static func shape(of matte: PersonMatteFrame) -> [UInt8]? {
        matte.withSamples { base, width, height, stride -> [UInt8] in
            var cells = [UInt8]()
            cells.reserveCapacity(32 * 18)
            for row in 0..<18 {
                let y = min(height - 1, (row * 2 + 1) * height / 36)
                for column in 0..<32 {
                    let x = min(width - 1, (column * 2 + 1) * width / 64)
                    cells.append(base[y * stride + x])
                }
            }
            return cells
        }
    }

    func append(_ image: CIImage, shape: [UInt8]?, at time: CMTime, context: CIContext) throws {
        guard writer.status == .writing else { throw writer.error ?? CameraFailure.cloneFailed }
        guard time.isNumeric, image.extent.size == size else { return }
        let first = start ?? time
        start = first
        let relative = CMTimeSubtract(time, first)
        guard relative >= .zero, !last.isValid || relative > last, input.isReadyForMoreMediaData else { return }
        guard let pool = adaptor.pixelBufferPool else { throw CameraFailure.cloneFailed }
        let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 8] as CFDictionary
        var pixelBuffer: CVPixelBuffer?
        let result = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &pixelBuffer)
        if result == kCVReturnWouldExceedAllocationThreshold { return }
        guard result == kCVReturnSuccess, let pixelBuffer = pixelBuffer else { throw CameraFailure.cloneFailed }
        context.render(image, to: pixelBuffer, bounds: CGRect(origin: .zero, size: size), colorSpace: CaptureMedia.colorSpace)
        guard adaptor.append(pixelBuffer, withPresentationTime: relative) else {
            throw writer.error ?? CameraFailure.cloneFailed
        }
        last = relative
        duration = relative.seconds
        if let shape = shape { shapes.append((duration, shape)) }
    }

    func finish(_ complete: @escaping (Result<CloneClip, Error>) -> Void) {
        guard writer.status == .writing, duration >= 1 else {
            cancel()
            complete(.failure(CameraFailure.cloneFailed))
            return
        }
        let clip = CloneClip(url: url, size: size, duration: duration, loopEnd: Self.loopEnd(shapes, duration: duration))
        input.markAsFinished()
        writer.finishWriting { [self] in
            if writer.status == .completed {
                complete(.success(clip))
            } else {
                try? FileManager.default.removeItem(at: url)
                complete(.failure(writer.error ?? CameraFailure.cloneFailed))
            }
        }
    }

    func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }

    // The moment in the last part of the clip whose outline best matches the first frame.
    private static func loopEnd(_ shapes: [(time: Double, cells: [UInt8])], duration: Double) -> Double {
        guard let first = shapes.first, duration > 4 else { return duration }
        let earliest = max(3, duration * 0.6)
        var best = duration
        var bestScore = Int.max
        for sample in shapes where sample.time >= earliest && sample.cells.count == first.cells.count {
            // A small bias toward later moments keeps more of the clip when matches are close.
            var score = Int((duration - sample.time) * 40)
            for index in sample.cells.indices {
                score += abs(Int(sample.cells[index]) - Int(first.cells[index]))
            }
            if score < bestScore {
                bestScore = score
                best = sample.time
            }
        }
        return best
    }
}

/// Decodes the clone clip in order, one frame at a time.
private final class CloneStream {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var upcoming: (image: CIImage, time: Double)?
    private var current: CIImage?

    init?(clip: CloneClip) {
        let asset = AVURLAsset(url: clip.url)
        guard let track = asset.tracks(withMediaType: .video).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        self.reader = reader
        self.output = output
    }

    deinit { reader.cancelReading() }

    /// The latest frame at or before `time` seconds into the clip. After the end, the last frame stays.
    func image(at time: Double) -> CIImage? {
        while true {
            if upcoming == nil { upcoming = readNext() }
            guard let next = upcoming, next.time <= time + 0.001 else { break }
            current = next.image
            upcoming = nil
        }
        return current ?? upcoming?.image
    }

    private func readNext() -> (image: CIImage, time: Double)? {
        guard reader.status == .reading, let sample = output.copyNextSampleBuffer(),
              let pixels = CMSampleBufferGetImageBuffer(sample) else { return nil }
        let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        return (CIImage(cvPixelBuffer: pixels, options: [.colorSpace: CaptureMedia.colorSpace]), time)
    }
}

/// Plays the clone. Recordings play it once from the start and hold the last frame; the preview loops,
/// blending from the best-matching moment near the end back into the start so there's no jump.
final class ClonePlayer {
    private static let blend = 0.5

    let clip: CloneClip
    private var main: CloneStream?
    private var next: CloneStream?
    private var position = 0.0
    private var lastTime: Double?
    private var once = false

    init(clip: CloneClip) { self.clip = clip }

    func restart(once: Bool) {
        self.once = once
        main = nil
        next = nil
        position = 0
        lastTime = nil
    }

    /// `time` is the camera frame's time in seconds; the clone advances by the time between frames.
    func frame(at time: Double) -> CIImage? {
        let step = lastTime.map { min(0.25, max(0, time - $0)) } ?? 0
        lastTime = time
        position += step
        if once || clip.loopEnd < Self.blend * 2 {
            return stream(&main)?.image(at: min(position, clip.duration))
        }
        let blendStart = clip.loopEnd - Self.blend
        if position >= clip.loopEnd {
            // The second stream started at the beginning when the blend began and takes over.
            main = next
            next = nil
            position -= blendStart
        }
        guard let current = stream(&main)?.image(at: position) else { return nil }
        guard position > blendStart, let start = stream(&next)?.image(at: position - blendStart) else { return current }
        let amount = min(1, (position - blendStart) / Self.blend)
        return current.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: start, kCIInputTimeKey: amount
        ])
    }

    private func stream(_ stream: inout CloneStream?) -> CloneStream? {
        if stream == nil { stream = CloneStream(clip: clip) }
        return stream
    }
}
