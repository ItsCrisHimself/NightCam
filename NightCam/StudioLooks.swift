import CoreImage

enum StudioStyle: Int {
    case nightCity = 0
    case blacklight = 1
    case infraredFilm = 2
    case risograph = 3
    case hologram = 4
    case dreamglass = 5
    case blackoutStudio = 6
    case liquidChrome = 7
    case paparazziFlash = 8

    var controls: (amount: String, palette: String, detail: String) {
        switch self {
        case .nightCity: return ("Glow", "Color split", "Shadow depth")
        case .blacklight: return ("Glow", "UV palette", "Fluorescence")
        case .infraredFilm: return ("Foliage shift", "Film color", "Sky depth")
        case .risograph: return ("Dot size", "Ink color", "Paper grain")
        case .hologram: return ("RGB split", "Beam color", "Scan lines")
        case .dreamglass: return ("Bloom", "Halo color", "Diffusion")
        case .blackoutStudio: return ("Shadow depth", "Room visibility", "Subject light")
        case .liquidChrome: return ("Shine", "Metal", "Surface detail")
        case .paparazziFlash: return ("Flash strength", "Shadow depth", "Grain")
        }
    }

    var defaultTuning: StudioTuning {
        switch self {
        case .blackoutStudio: return StudioTuning(amount: 0.60, palette: 0.10, detail: 0.55)
        case .liquidChrome: return StudioTuning(amount: 0.75, detail: 0.50)
        case .paparazziFlash: return StudioTuning(amount: 0.75, palette: 0.60, detail: 0.40)
        default: return StudioTuning()
        }
    }
}

enum MetalFinish: String, CaseIterable {
    case silver = "Silver"
    case gold = "Gold"
    case blueSteel = "Blue steel"

    var tint: CIVector {
        switch self {
        case .silver: return CIVector(x: 0.92, y: 0.97, z: 1.00)
        case .gold: return CIVector(x: 1.00, y: 0.72, z: 0.34)
        case .blueSteel: return CIVector(x: 0.46, y: 0.72, z: 1.00)
        }
    }
}

struct StudioTuning {
    var amount = 0.55
    var palette = 0.50
    var detail = 0.50
    var metalFinish = MetalFinish.silver
}

enum StudioLooks {
    private static let effectKernel = makeKernel("studioLook")
    private static let highlightKernel = makeKernel("studioHighlights")
    private static let blackoutKernel = makeKernel("blackoutStudioLook")
    private static let chromeKernel = makeKernel("liquidChromeLook")
    private static let flashKernel = makeKernel("paparazziFlashLook")

    static func apply(_ style: StudioStyle, to image: CIImage, tuning: StudioTuning,
                      personMatte: CIImage?, grainPhase: Double) -> CIImage {
        let extent = image.extent
        let shortSide = min(extent.width, extent.height)
        guard shortSide > 0 else { return image }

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
        case .blackoutStudio:
            guard let matte = personMatte else { return image }
            let settings = CIVector(x: CGFloat(tuning.amount), y: CGFloat(tuning.palette), z: CGFloat(tuning.detail))
            return blackoutKernel?.apply(extent: extent, arguments: [image, matte, settings]) ?? image
        case .liquidChrome:
            guard let matte = personMatte, let chromeKernel = chromeKernel else { return image }
            let surface = blur(image, fraction: 0.0035)
            return chromeKernel.apply(extent: extent, arguments: [image, surface, matte, tuning.metalFinish.tint,
                                                                  tuning.amount, tuning.detail]) ?? image
        case .paparazziFlash:
            let settings = CIVector(x: CGFloat(tuning.amount), y: CGFloat(tuning.palette),
                                    z: CGFloat(tuning.detail), w: CGFloat(grainPhase))
            let frame = CIVector(x: extent.minX, y: extent.minY, z: extent.width, w: extent.height)
            return flashKernel?.apply(extent: extent, arguments: [image, settings, frame]) ?? image
        }

        let settings = CIVector(x: CGFloat(style.rawValue), y: CGFloat(tuning.amount),
                                z: CGFloat(tuning.palette), w: CGFloat(tuning.detail))
        let frame = CIVector(x: extent.minX, y: extent.minY, z: shortSide, w: extent.height)
        return effectKernel?.apply(extent: extent, arguments: [image, detail, halo, settings, frame]) ?? image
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
