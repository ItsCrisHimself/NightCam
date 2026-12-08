import SwiftUI
import MetalKit
import CoreImage
import AVKit

/// The latest frame, upright as it's recorded, and how it was turned from the portrait camera frame.
final class PreviewFrames {
    private let lock = NSLock()
    private var image: CIImage?
    private var turn = DeviceTurn.portrait

    func store(_ image: CIImage?, turn: DeviceTurn = .portrait) {
        lock.lock()
        self.image = image
        self.turn = turn
        lock.unlock()
    }

    func current() -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        return image
    }

    /// The frame turned to suit a screen laid out for `screen`, whichever way it was recorded.
    func current(for screen: DeviceTurn) -> CIImage? {
        lock.lock()
        let image = self.image
        let turn = self.turn
        lock.unlock()
        guard let image = image else { return nil }
        return turn == screen ? image : screen.upright(turn.onScreen(image))
    }
}

struct MetalPreview: UIViewRepresentable {
    let device: MTLDevice?
    let frames: PreviewFrames
    let framing: ViewfinderFraming
    /// Called when a volume button or a Bluetooth camera remote is pressed.
    var onCaptureButton: () -> Void = {}

    func makeCoordinator() -> Renderer { Renderer(device: device, frames: frames, framing: framing) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = false
        view.preferredFramesPerSecond = 30
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.delegate = context.coordinator
        context.coordinator.onCaptureButton = onCaptureButton
        // Volume buttons and Bluetooth selfie remotes (which press volume up) work the shutter, as in the
        // Camera app, instead of changing the volume.
        if #available(iOS 17.2, *) {
            let coordinator = context.coordinator
            view.addInteraction(AVCaptureEventInteraction { event in
                if event.phase == .ended { coordinator.onCaptureButton() }
            })
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.framing = framing
        context.coordinator.onCaptureButton = onCaptureButton
    }

    final class Renderer: NSObject, MTKViewDelegate {
        var framing: ViewfinderFraming
        var onCaptureButton: () -> Void = {}
        private let queue: MTLCommandQueue?
        private let context: CIContext?
        private let frames: PreviewFrames
        private let available = DispatchSemaphore(value: 2)
        private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        private var displayedImage: CIImage?
        private var displayedSize: CGSize = .zero
        private var displayedFraming: ViewfinderFraming?
        private var displayedScreen = DeviceTurn.portrait
        /// When the screen last asked for a frame. A long gap means the main thread was stuck.
        private var lastCall = 0.0

        init(device: MTLDevice?, frames: PreviewFrames, framing: ViewfinderFraming) {
            queue = device?.makeCommandQueue()
            context = device.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false]) }
            self.frames = frames
            self.framing = framing
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            let now = ProcessInfo.processInfo.systemUptime
            if lastCall > 0, now - lastCall < 5 { PerfMeter.shared.time("screen.gap", milliseconds: (now - lastCall) * 1000) }
            lastCall = now
            let screen = DeviceTurn(interface: view.window?.windowScene?.interfaceOrientation ?? .portrait)
            let stored = frames.current()
            let size = view.drawableSize
            let framing = self.framing
            guard size.width > 0, size.height > 0,
                  stored !== displayedImage || size != displayedSize || framing != displayedFraming
                    || screen != displayedScreen,
                  let queue = queue, let context = context, let colorSpace = colorSpace,
                  available.wait(timeout: .now()) == .success else { return }
            guard let drawable = view.currentDrawable, let buffer = queue.makeCommandBuffer() else {
                available.signal()
                return
            }

            let bounds = CGRect(origin: .zero, size: size)
            let black = CIImage(color: .black).cropped(to: bounds)
            if let image = frames.current(for: screen) {
                let frame = framing.imageFrame(imageSize: image.extent.size, viewSize: size)
                let scale = frame.width / image.extent.width
                let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                                  tx: frame.minX - image.extent.minX * scale,
                                                  ty: frame.minY - image.extent.minY * scale)
                let preview = image.transformed(by: transform).composited(over: black)
                context.render(preview, to: drawable.texture,
                               commandBuffer: buffer, bounds: bounds, colorSpace: colorSpace)
            } else {
                context.render(black, to: drawable.texture, commandBuffer: buffer,
                               bounds: bounds, colorSpace: colorSpace)
            }
            displayedImage = stored
            displayedSize = size
            displayedFraming = framing
            displayedScreen = screen
            buffer.addCompletedHandler { [available, stored] _ in
                withExtendedLifetime(stored) {
                    _ = available.signal()
                }
            }
            buffer.present(drawable)
            buffer.commit()
            PerfMeter.shared.count("screen.shown")
        }
    }
}

