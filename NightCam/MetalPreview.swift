import SwiftUI
import MetalKit
import CoreImage

final class PreviewFrames {
    private let lock = NSLock()
    private var image: CIImage?

    func store(_ image: CIImage?) {
        lock.lock()
        self.image = image
        lock.unlock()
    }

    func current() -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        return image
    }
}

struct MetalPreview: UIViewRepresentable {
    let device: MTLDevice?
    let frames: PreviewFrames

    func makeCoordinator() -> Renderer { Renderer(device: device, frames: frames) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = false
        view.preferredFramesPerSecond = 30
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {}

    final class Renderer: NSObject, MTKViewDelegate {
        private let queue: MTLCommandQueue?
        private let context: CIContext?
        private let frames: PreviewFrames
        private let available = DispatchSemaphore(value: 2)
        private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        private var displayedImage: CIImage?
        private var displayedSize: CGSize = .zero

        init(device: MTLDevice?, frames: PreviewFrames) {
            queue = device?.makeCommandQueue()
            context = device.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false]) }
            self.frames = frames
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            let image = frames.current()
            let size = view.drawableSize
            guard size.width > 0, size.height > 0,
                  image !== displayedImage || size != displayedSize,
                  let queue = queue, let context = context, let colorSpace = colorSpace,
                  available.wait(timeout: .now()) == .success else { return }
            guard let drawable = view.currentDrawable, let buffer = queue.makeCommandBuffer() else {
                available.signal()
                return
            }

            let bounds = CGRect(origin: .zero, size: size)
            let black = CIImage(color: .black).cropped(to: bounds)
            if let image = image {
                let fit = CGRect.cameraFit(imageSize: image.extent.size, viewSize: size)
                let scale = fit.width / image.extent.width
                let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                                  tx: fit.minX - image.extent.minX * scale,
                                                  ty: fit.minY - image.extent.minY * scale)
                let preview = image.transformed(by: transform).composited(over: black)
                context.render(preview, to: drawable.texture,
                               commandBuffer: buffer, bounds: bounds, colorSpace: colorSpace)
            } else {
                context.render(black, to: drawable.texture, commandBuffer: buffer,
                               bounds: bounds, colorSpace: colorSpace)
            }
            displayedImage = image
            displayedSize = size
            buffer.addCompletedHandler { [available, image] _ in
                withExtendedLifetime(image) {
                    _ = available.signal()
                }
            }
            buffer.present(drawable)
            buffer.commit()
        }
    }
}

