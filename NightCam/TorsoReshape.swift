import CoreImage
import Vision
import simd

enum TorsoWarp {
    private static let manualKernel = makeKernel(named: "reshapeFixedTorso")

    static var isManualAvailable: Bool { manualKernel != nil }

    private static func makeKernel(named name: String) -> CIWarpKernel? {
        guard let library = ImageKernels.library else { return nil }
        return try? CIWarpKernel(functionName: name, fromMetalLibraryData: library)
    }

    static func applyManual(to image: CIImage, settings: TorsoReshapeSettings,
                            following center: CGPoint? = nil, visibility: Double = 1) -> CIImage? {
        let extent = image.extent
        let amount = min(1, max(0, settings.strength)) * 0.23 * visibility
        guard amount > 0, extent.width > 0, extent.height > 0 else { return image }
        let guide = settings.manual.guide(in: CGRect(origin: .zero, size: extent.size), following: center)
        let target = CIVector(x: extent.minX + guide.midX, y: extent.maxY - guide.midY,
                              z: guide.width / 2, w: guide.height / 2)
        let reshape = CIVector(x: CGFloat(amount), y: CGFloat(settings.manual.profile.direction),
                               z: ManualTorsoTarget.guideToWaistRatio)
        let padding = ceil(guide.width / 2 * CGFloat(amount)) + 2
        return manualKernel?.apply(extent: extent, roiCallback: { _, rect in
            let needed = rect.insetBy(dx: -padding, dy: -1)
            return center == nil ? needed.intersection(extent) : needed
        }, image: center == nil ? image : image.clampedToExtent(), arguments: [target, reshape])
    }
}
