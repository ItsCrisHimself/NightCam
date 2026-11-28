import CoreImage

enum StudioStyle: Int {
    case nightCity = 0
    case blacklight = 1
    case infraredFilm = 2
    case risograph = 3
    case hologram = 4
    case dreamglass = 5

    var controls: (amount: String, palette: String, detail: String) {
        switch self {
        case .nightCity: return ("Glow", "Color split", "Shadow depth")
        case .blacklight: return ("Glow", "UV palette", "Fluorescence")
        case .infraredFilm: return ("Foliage shift", "Film color", "Sky depth")
        case .risograph: return ("Dot size", "Ink color", "Paper grain")
        case .hologram: return ("RGB split", "Beam color", "Scan lines")
        case .dreamglass: return ("Bloom", "Halo color", "Diffusion")
        }
    }
}

struct StudioTuning {
    var amount = 0.55
    var palette = 0.50
    var detail = 0.50
}

enum StudioLooks {
    private static let effectKernel = makeKernel("studioLook")
    private static let highlightKernel = makeKernel("studioHighlights")

    static func apply(_ style: StudioStyle, to image: CIImage, tuning: StudioTuning) -> CIImage {
        let extent = image.extent
        let shortSide = min(extent.width, extent.height)
        guard shortSide > 0, let effectKernel = effectKernel else { return image }

        var detail = image
        var halo = image
        switch style {
        case .nightCity, .blacklight:
            halo = highlights(image, style: style, spread: 0.013 + tuning.amount * 0.019)
        case .hologram:
            if tuning.amount > 0 {
                let shift = shortSide * CGFloat(tuning.amount) * 0.024
                let clamped = image.clampedToExtent()
                detail = clamped.transformed(by: CGAffineTransform(translationX: shift, y: 0)).cropped(to: extent)
                halo = clamped.transformed(by: CGAffineTransform(translationX: -shift, y: 0)).cropped(to: extent)
            }
        case .dreamglass:
            detail = blur(image, fraction: 0.002 + tuning.detail * 0.014)
            halo = highlights(image, style: style, spread: 0.024 + tuning.detail * 0.029)
        case .infraredFilm, .risograph:
            break
        }

        let settings = CIVector(x: CGFloat(style.rawValue), y: CGFloat(tuning.amount),
                                z: CGFloat(tuning.palette), w: CGFloat(tuning.detail))
        let frame = CIVector(x: extent.minX, y: extent.minY, z: shortSide, w: extent.height)
        return effectKernel.apply(extent: extent, arguments: [image, detail, halo, settings, frame]) ?? image
    }

    private static func highlights(_ image: CIImage, style: StudioStyle, spread: Double) -> CIImage {
        blur(image, fraction: spread, threshold: style == .dreamglass ? 0.46 : 0.34)
    }

    private static func blur(_ image: CIImage, fraction: Double, threshold: Double? = nil) -> CIImage {
        let extent = image.extent
        let scale = min(1, 720 / max(extent.width, extent.height))
        let reduced = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let source: CIImage
        if let threshold = threshold {
            source = highlightKernel?.apply(extent: reduced.extent, arguments: [reduced, threshold]) ?? reduced
        } else {
            source = reduced
        }
        let radius = min(reduced.extent.width, reduced.extent.height) * CGFloat(fraction)
        return source.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: reduced.extent)
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            .cropped(to: extent)
    }

    private static func makeKernel(_ name: String) -> CIColorKernel? {
        guard let library = ImageKernels.library else { return nil }
        return try? CIColorKernel(functionName: name, fromMetalLibraryData: library)
    }
}
