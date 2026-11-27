import AVFoundation
import CoreImage
import Metal

enum ExposureStyle: UInt32, CaseIterable, Identifiable {
    case light, trails

    var id: Self { self }
    var label: String { self == .light ? "Light" : "Trails" }
}

struct LongExposureSettings {
    static let durations = [5, 10, 15, 30, 60]

    var seconds = 10
    var style = ExposureStyle.light
    var farFocus = false
}

final class ExposureRun {
    let settings: LongExposureSettings
    let effects: FrameEffects
    var camera: ExposureCameraState?
    var adjustedTime: CMTime?
    var accumulator: ExposureAccumulator?
    var deadline: DispatchTime?
    var nextPreview = DispatchTime.now()
    var timer: DispatchSourceTimer?

    init(settings: LongExposureSettings, effects: FrameEffects) {
        self.settings = settings
        self.effects = effects
    }
}

struct ExposureCameraState {
    let device: AVCaptureDevice
    private let exposure: AVCaptureDevice.ExposureMode
    private let focus: AVCaptureDevice.FocusMode
    private let whiteBalance: AVCaptureDevice.WhiteBalanceMode
    private let minFrameDuration: CMTime
    private let maxFrameDuration: CMTime

    init(_ device: AVCaptureDevice) {
        self.device = device
        exposure = device.exposureMode
        focus = device.focusMode
        whiteBalance = device.whiteBalanceMode
        minFrameDuration = device.activeVideoMinFrameDuration
        maxFrameDuration = device.activeVideoMaxFrameDuration
    }

    func restore() throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        if device.isExposureModeSupported(exposure) { device.exposureMode = exposure }
        if device.isFocusModeSupported(focus) { device.focusMode = focus }
        if device.isWhiteBalanceModeSupported(whiteBalance) { device.whiteBalanceMode = whiteBalance }
        if device.activeVideoMinFrameDuration != minFrameDuration { device.activeVideoMinFrameDuration = minFrameDuration }
        if device.activeVideoMaxFrameDuration != maxFrameDuration { device.activeVideoMaxFrameDuration = maxFrameDuration }
    }
}

final class ExposureAccumulator {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let context: CIContext
    private let accumulate: MTLComputePipelineState
    private let resolve: MTLComputePipelineState
    private let input: MTLTexture
    private let stack: MTLBuffer
    private let bounds: CGRect
    private let style: ExposureStyle
    private let linearColor = CGColorSpace(name: CGColorSpace.linearSRGB) ?? CGColorSpaceCreateDeviceRGB()
    private var frames: UInt32 = 0

    init(device: MTLDevice, context: CIContext, size: CGSize, style: ExposureStyle) throws {
        self.device = device
        self.context = context
        self.style = style
        bounds = CGRect(origin: .zero, size: size)
        let width = Int(size.width)
        let height = Int(size.height)
        let bytes = width * height * MemoryLayout<SIMD4<Float>>.stride
        guard width > 0, height > 0, bytes <= device.maxBufferLength,
              let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary(),
              let accumulate = library.makeFunction(name: "accumulateFrame"),
              let resolve = library.makeFunction(name: "resolveStack"),
              let stack = device.makeBuffer(length: bytes, options: .storageModePrivate),
              let input = Self.makeTexture(device: device, width: width, height: height) else {
            throw CameraFailure.exposureProcessing
        }
        self.queue = queue
        self.stack = stack
        self.input = input
        self.accumulate = try device.makeComputePipelineState(function: accumulate)
        self.resolve = try device.makeComputePipelineState(function: resolve)
    }

    func append(_ image: CIImage) throws {
        guard image.extent == bounds, let command = queue.makeCommandBuffer() else {
            throw CameraFailure.exposureProcessing
        }
        context.render(image, to: input, commandBuffer: command, bounds: bounds, colorSpace: linearColor)
        guard let encoder = command.makeComputeCommandEncoder() else { throw CameraFailure.exposureProcessing }
        var index = frames
        var mode = style.rawValue
        encoder.setComputePipelineState(accumulate)
        encoder.setTexture(input, index: 0)
        encoder.setBuffer(stack, offset: 0, index: 0)
        encoder.setBytes(&index, length: MemoryLayout<UInt32>.size, index: 1)
        encoder.setBytes(&mode, length: MemoryLayout<UInt32>.size, index: 2)
        dispatch(encoder, pipeline: accumulate, width: input.width, height: input.height)
        try run(command)
        frames += 1
    }

    func snapshot(fullResolution: Bool) throws -> CIImage {
        let longest = max(input.width, input.height)
        let scale = fullResolution ? 1 : min(1, 1600.0 / Double(longest))
        let width = max(1, Int((Double(input.width) * scale).rounded()))
        let height = max(1, Int((Double(input.height) * scale).rounded()))
        guard frames > 0, let texture = Self.makeTexture(device: device, width: width, height: height),
              let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
            throw CameraFailure.exposureProcessing
        }
        var sourceSize = SIMD2<UInt32>(UInt32(input.width), UInt32(input.height))
        encoder.setComputePipelineState(resolve)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(stack, offset: 0, index: 0)
        encoder.setBytes(&sourceSize, length: MemoryLayout<SIMD2<UInt32>>.size, index: 1)
        dispatch(encoder, pipeline: resolve, width: width, height: height)
        try run(command)
        guard let image = CIImage(mtlTexture: texture, options: [.colorSpace: linearColor]) else {
            throw CameraFailure.exposureProcessing
        }
        return image
    }

    private static func makeTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        return device.makeTexture(descriptor: descriptor)
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState,
                          width: Int, height: Int) {
        let groupWidth = pipeline.threadExecutionWidth
        let groupHeight = min(8, pipeline.maxTotalThreadsPerThreadgroup / groupWidth)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: groupWidth, height: groupHeight, depth: 1))
        encoder.endEncoding()
    }

    private func run(_ command: MTLCommandBuffer) throws {
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw command.error ?? CameraFailure.exposureProcessing }
    }
}
