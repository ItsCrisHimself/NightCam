import CoreImage

/// A six-pack shaded onto the stomach. It only changes brightness (with a little extra warmth in the
/// grooves), so the skin's own color, texture and lighting stay underneath.
struct AbsSettings {
    static let widthRange = 0.12...0.60
    static let heightRange = 0.10...0.50
    /// Rows of blocks above the navel: 2 gives a four-pack, 3 a six-pack, 4 an eight-pack.
    static let rowChoices = [2, 3, 4]

    var strength = 0.0
    var depth = 0.5
    var rows = 3
    var center = CGPoint(x: 0.5, y: 0.47)
    var width = 0.28
    var height = 0.24
    var followHips = false
    /// Where the abs sit relative to the followed waist point, as fractions of the frame.
    var followOffset = CGPoint(x: 0, y: -0.11)

    var isFollowingHips: Bool { strength > 0 && followHips }

    // UI coordinates start at the top-left; sizes are fractions of the camera frame.
    func guide(in frame: CGRect, following followedCenter: CGPoint? = nil) -> CGRect {
        let width = CGFloat(min(Self.widthRange.upperBound, max(Self.widthRange.lowerBound, self.width)))
        let height = CGFloat(min(Self.heightRange.upperBound, max(Self.heightRange.lowerBound, self.height)))
        let centerX = followedCenter?.x ?? min(1 - width / 2, max(width / 2, center.x))
        let centerY = followedCenter?.y ?? min(1 - height / 2, max(height / 2, center.y))
        return CGRect(x: frame.minX + (centerX - width / 2) * frame.width,
                      y: frame.minY + (centerY - height / 2) * frame.height,
                      width: width * frame.width, height: height * frame.height)
    }
}

enum AbsShading {
    private static let kernel: CIColorKernel? = {
        guard let library = ImageKernels.library else { return nil }
        return try? CIColorKernel(functionName: "absLook", fromMetalLibraryData: library)
    }()

    static var isAvailable: Bool { kernel != nil }

    /// `center` is a followed position in UI coordinates; without it the manual placement is used.
    static func apply(to image: CIImage, settings: AbsSettings, following center: CGPoint? = nil,
                      visibility: Double = 1) -> CIImage? {
        let extent = image.extent
        let amount = min(1, max(0, settings.strength)) * visibility
        guard amount > 0, extent.width > 0, extent.height > 0, let kernel = kernel else { return nil }
        let guide = settings.guide(in: CGRect(origin: .zero, size: extent.size), following: center)
        let target = CIVector(x: extent.minX + guide.midX, y: extent.maxY - guide.midY,
                              z: guide.width / 2, w: guide.height / 2)
        let region = CGRect(x: target.x - target.z, y: target.y - target.w,
                            width: target.z * 2, height: target.w * 2).intersection(extent)
        guard !region.isEmpty else { return image }
        // A lightly blurred copy steadies the skin detection against pores and hair.
        let scale = min(1, 480 / max(extent.width, extent.height))
        let close = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2.0])
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            .cropped(to: extent)
        let controls = CIVector(x: CGFloat(amount), y: CGFloat(settings.depth), z: CGFloat(settings.rows), w: 0)
        guard let shaded = kernel.apply(extent: region, arguments: [image, close, target, controls]) else { return nil }
        return shaded.composited(over: image)
    }

    static func applyPhoto(_ image: CIImage, settings: AbsSettings, reference: HipAnchor?) -> CIImage? {
        guard settings.strength > 0 else { return nil }
        guard settings.followHips else { return apply(to: image, settings: settings) }
        let preferred = CGPoint(x: settings.center.x, y: settings.center.y + 0.16)
        guard let anchor = HipFollower.photoAnchor(for: image, preferred: preferred, reference: reference) else { return nil }
        return apply(to: image, settings: settings, following: anchor.target(offset: settings.followOffset))
    }
}
