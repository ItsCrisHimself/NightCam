import CoreImage
import Foundation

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
    case stageTan = 9
    case marbleStatue = 10
    case bodyOil = 11
    case bronzeStatue = 13
    case onyx = 15
    case blackGold = 16
    case blockbuster = 17
    case colorPop = 18
    case spartan = 19
    case goldenEra = 20
    case crimson = 21
    case anime = 22
    case skinTone = 23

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
        case .stageTan: return ("Tan depth", "Sheen", "Definition")
        case .marbleStatue: return ("Relief", "Stone tone", "Veining")
        case .bodyOil: return ("Gloss", "Shine spread", "Highlight warmth")
        case .bronzeStatue: return ("Polish", "Patina", "Surface detail")
        case .onyx: return ("Polish", "Edge light", "Surface detail")
        case .blackGold: return ("Polish", "Gold lines", "Surface detail")
        case .blockbuster: return ("Grade", "Teal", "Contrast")
        case .colorPop: return ("Body color", "Dim background", "Contrast")
        case .spartan: return ("Grit", "Bronze", "Grain")
        case .goldenEra: return ("Fade", "Warmth", "Grain")
        case .crimson: return ("Darkness", "Heat", "Contrast")
        case .anime: return ("Line weight", "Shading", "Muscle lines")
        case .skinTone: return ("Depth", "Undertone", "Sheen")
        }
    }

    var usesPersonMatte: Bool {
        switch self {
        case .stageTan, .bodyOil, .marbleStatue, .blackoutStudio, .liquidChrome, .bronzeStatue, .onyx, .blackGold,
             .blockbuster, .colorPop, .spartan, .goldenEra, .crimson, .anime, .skinTone:
            return true
        default: return false
        }
    }

    var defaultTuning: StudioTuning {
        switch self {
        case .blackoutStudio: return StudioTuning(amount: 0.60, palette: 0.10, detail: 0.55)
        case .liquidChrome: return StudioTuning(amount: 0.75, detail: 0.50)
        case .paparazziFlash: return StudioTuning(amount: 0.75, palette: 0.60, detail: 0.40)
        case .stageTan: return StudioTuning(amount: 0.55, palette: 0.25, detail: 0.70)
        case .marbleStatue: return StudioTuning(amount: 0.65, palette: 0, detail: 0.35)
        case .bodyOil: return StudioTuning(amount: 0.70, palette: 0.40, detail: 0.25)
        case .bronzeStatue: return StudioTuning(amount: 0.60, palette: 0.35, detail: 0.50)
        case .onyx: return StudioTuning(amount: 0.60, palette: 0.50, detail: 0.45)
        case .blackGold: return StudioTuning(amount: 0.55, palette: 0.50, detail: 0.40)
        case .blockbuster: return StudioTuning(amount: 0.85, palette: 0.50, detail: 0.50)
        case .colorPop: return StudioTuning(amount: 0.50, palette: 0.30, detail: 0.50)
        case .spartan: return StudioTuning(amount: 0.60, palette: 0.50, detail: 0.40)
        case .goldenEra: return StudioTuning(amount: 0.50, palette: 0.55, detail: 0.45)
        case .crimson: return StudioTuning(amount: 0.60, palette: 0.45, detail: 0.50)
        case .anime: return StudioTuning(amount: 0.55, palette: 0.50, detail: 0.50)
        case .skinTone: return StudioTuning(amount: 0.50, palette: 0.35, detail: 0.50)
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

enum TanTone: String, CaseIterable {
    case golden = "Golden"
    case bronze = "Bronze"
    case deep = "Deep"

    var pigment: CIVector {
        switch self {
        case .golden: return CIVector(x: 1.0, y: 0.78, z: 0.49, w: 0.34)
        case .bronze: return CIVector(x: 1.0, y: 0.67, z: 0.48, w: 0.43)
        case .deep: return CIVector(x: 1.0, y: 0.58, z: 0.46, w: 0.52)
        }
    }
}

struct StudioTuning {
    var amount = 0.55
    var palette = 0.50
    var detail = 0.50
    var metalFinish = MetalFinish.silver
    var tanTone = TanTone.bronze
    var vascularDetail = 0.0
}

enum StudioLooks {
    private static let effectKernel = makeKernel("studioLook")
    private static let highlightKernel = makeKernel("studioHighlights")
    private static let blackoutKernel = makeKernel("blackoutStudioLook")
    private static let chromeKernel = makeKernel("liquidChromeLook")
    private static let flashKernel = makeKernel("paparazziFlashLook")
    private static let stageTanKernel = makeKernel("stageTanLook")
    private static let marbleKernel = makeKernel("marbleStatueLook")
    private static let bodyOilKernel = makeKernel("bodyOilLook")
    private static let bronzeKernel = makeKernel("bronzeStatueLook")
    private static let onyxKernel = makeKernel("onyxLook")
    private static let blockbusterKernel = makeKernel("blockbusterLook")
    private static let colorPopKernel = makeKernel("colorPopLook")
    private static let spartanKernel = makeKernel("spartanLook")
    private static let goldenEraKernel = makeKernel("goldenEraLook")
    private static let crimsonKernel = makeKernel("crimsonLook")
    private static let animeKernel = makeKernel("animeBodyLook")
    private static let skinToneKernel = makeKernel("skinToneLook")
    private static let anchor = SubjectAnchor()

    static func apply(_ style: StudioStyle, to image: CIImage, tuning: StudioTuning,
                      personMatte: PersonMatteFrame?, grainPhase: Double) -> CIImage {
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
            guard let matte = personMatte?.image else { return image }
            let settings = CIVector(x: CGFloat(tuning.amount), y: CGFloat(tuning.palette), z: CGFloat(tuning.detail))
            return blackoutKernel?.apply(extent: extent, arguments: [image, matte, settings]) ?? image
        case .liquidChrome:
            guard let matte = personMatte?.image, let chromeKernel = chromeKernel else { return image }
            let surface = blur(image, fraction: 0.0035)
            return chromeKernel.apply(extent: extent, arguments: [image, surface, matte, tuning.metalFinish.tint,
                                                                  tuning.amount, tuning.detail]) ?? image
        case .paparazziFlash:
            let settings = CIVector(x: CGFloat(tuning.amount), y: CGFloat(tuning.palette),
                                    z: CGFloat(tuning.detail), w: CGFloat(grainPhase))
            let frame = CIVector(x: extent.minX, y: extent.minY, z: extent.width, w: extent.height)
            return flashKernel?.apply(extent: extent, arguments: [image, settings, frame]) ?? image
        case .stageTan:
            guard let matte = personMatte?.image, let kernel = stageTanKernel,
                  tuning.amount > 0 || tuning.palette > 0 || tuning.detail > 0 || tuning.vascularDetail > 0 else { return image }
            let close = blur(image, fraction: 0.0055)
            let broad = blur(image, fraction: 0.033)
            let fine = tuning.vascularDetail > 0 ? blur(image, fraction: 0.0013, maximumDimension: 1600) : close
            let settings = CIVector(x: CGFloat(tuning.amount), y: CGFloat(tuning.detail),
                                    z: CGFloat(tuning.palette), w: CGFloat(tuning.vascularDetail))
            return kernel.apply(extent: extent, arguments: [image, close, broad, matte, fine, settings,
                                                            tuning.tanTone.pigment]) ?? image
        case .marbleStatue:
            guard let matte = personMatte, let bounds = matte.subjectBounds else { return image }
            let soft = blur(image, fraction: 0.004)
            let settings = CIVector(x: CGFloat(tuning.amount), y: CGFloat(tuning.palette), z: CGFloat(tuning.detail))
            let subject = CIVector(x: bounds.midX, y: bounds.minY, z: max(bounds.height, shortSide * 0.32))
            return marbleKernel?.apply(extent: extent, arguments: [image, soft, matte.image, settings, subject]) ?? image
        case .bodyOil:
            guard tuning.amount > 0, let matte = personMatte?.image, let kernel = bodyOilKernel else { return image }
            let surface = blur(image, fraction: 0.0038)
            let surrounding = blur(image, fraction: 0.025 + tuning.palette * 0.010)
            let settings = CIVector(x: CGFloat(tuning.amount), y: CGFloat(tuning.palette), z: CGFloat(tuning.detail))
            return kernel.apply(extent: extent, arguments: [image, surface, surrounding, matte, settings]) ?? image
        case .bronzeStatue:
            guard let matte = personMatte, let center = matte.subjectCenter, let kernel = bronzeKernel else { return image }
            let close = blur(image, fraction: 0.004)
            let broad = blur(image, fraction: 0.03)
            let settings = CIVector(x: CGFloat(tuning.amount), y: CGFloat(tuning.palette), z: CGFloat(tuning.detail))
            let subject = anchor.texture(following: center, in: extent)
            return kernel.apply(extent: extent, arguments: [image, close, broad, matte.image, settings, subject]) ?? image
        case .onyx, .blackGold:
            guard let matte = personMatte?.image, let kernel = onyxKernel else { return image }
            let gold = style == .blackGold
            let close = blur(image, fraction: 0.004)
            let line = gold ? blur(image, fraction: 0.006) : close
            let mid = gold ? blur(image, fraction: 0.02) : close
            let rims = edges(image, fraction: 0.006, intensity: 4)
            let settings = CIVector(x: CGFloat(tuning.amount), y: gold ? 0.3 : CGFloat(tuning.palette),
                                    z: CGFloat(tuning.detail), w: gold ? CGFloat(max(tuning.palette, 0.001)) : 0)
            return kernel.apply(extent: extent, arguments: [image, close, line, mid, rims, matte, settings]) ?? image
        case .blockbuster:
            guard let kernel = blockbusterKernel else { return image }
            let close = blur(image, fraction: 0.0055)
            let broad = blur(image, fraction: 0.033)
            return kernel.apply(extent: extent, arguments: [image, close, broad, personMask(personMatte, extent),
                                                            controlVector(tuning)]) ?? image
        case .colorPop:
            guard let kernel = colorPopKernel else { return image }
            let close = blur(image, fraction: 0.0055)
            return kernel.apply(extent: extent, arguments: [image, close, personMask(personMatte, extent),
                                                            controlVector(tuning)]) ?? image
        case .spartan:
            guard let kernel = spartanKernel else { return image }
            let close = blur(image, fraction: 0.0055)
            let broad = blur(image, fraction: 0.033)
            return kernel.apply(extent: extent, arguments: [image, close, broad, personMask(personMatte, extent),
                                                            controlVector(tuning, grainPhase: grainPhase),
                                                            frameVector(extent)]) ?? image
        case .goldenEra:
            guard let kernel = goldenEraKernel else { return image }
            let halo = blur(image, fraction: 0.02, threshold: 0.5)
            let close = blur(image, fraction: 0.0055)
            return kernel.apply(extent: extent, arguments: [image, halo, close, personMask(personMatte, extent),
                                                            controlVector(tuning, grainPhase: grainPhase),
                                                            frameVector(extent)]) ?? image
        case .crimson:
            guard let kernel = crimsonKernel else { return image }
            return kernel.apply(extent: extent, arguments: [image, personMask(personMatte, extent), controlVector(tuning)]) ?? image
        case .skinTone:
            guard tuning.amount > 0, let matte = personMatte?.image, let kernel = skinToneKernel else { return image }
            let close = blur(image, fraction: 0.0055)
            let broad = blur(image, fraction: 0.033)
            return kernel.apply(extent: extent, arguments: [image, close, broad, matte, controlVector(tuning)]) ?? image
        case .anime:
            return anime(image, tuning: tuning, matte: personMatte?.image)
        }

        let settings = CIVector(x: CGFloat(style.rawValue), y: CGFloat(tuning.amount),
                                z: CGFloat(tuning.palette), w: CGFloat(tuning.detail))
        let frame = CIVector(x: extent.minX, y: extent.minY, z: shortSide, w: extent.height)
        return effectKernel?.apply(extent: extent, arguments: [image, detail, halo, settings, frame]) ?? image
    }

    /// Draws the frame as anime: cel-shaded skin in your own tone, an outline around your body,
    /// muscle lines from your real shading, and a softer painted background.
    private static func anime(_ image: CIImage, tuning: StudioTuning, matte: CIImage?) -> CIImage {
        guard let kernel = animeKernel else { return image }
        let extent = image.extent
        let scale = min(1, 1152 / max(extent.width, extent.height))
        let shrink = CGAffineTransform(scaleX: scale, y: scale)
        let working = image.transformed(by: shrink)
        let area = working.extent
        let paint = working.clampedToExtent().applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": 0.06, "inputSharpness": 0.1
        ]).cropped(to: area)
        let flat = blur(paint, fraction: 0.004)
        let mid = blur(paint, fraction: 0.016)
        let region = blur(paint, fraction: 0.08)
        let lines = paint.clampedToExtent()
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
            .applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 2.0])
            .cropped(to: area)
        let person = matte?.transformed(by: shrink).cropped(to: area) ?? CIImage(color: .black).cropped(to: area)
        let outline = blur(person, fraction: 0.002 + tuning.amount * 0.006)
        let drawn = kernel.apply(extent: area, arguments: [paint, flat, mid, region, lines, person, outline,
                                                           controlVector(tuning)]) ?? paint
        return drawn.transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)).cropped(to: extent)
    }

    private static func controlVector(_ tuning: StudioTuning) -> CIVector {
        CIVector(x: CGFloat(tuning.amount), y: CGFloat(tuning.palette), z: CGFloat(tuning.detail))
    }

    private static func controlVector(_ tuning: StudioTuning, grainPhase: Double) -> CIVector {
        CIVector(x: CGFloat(tuning.amount), y: CGFloat(tuning.palette), z: CGFloat(tuning.detail), w: CGFloat(grainPhase))
    }

    private static func frameVector(_ extent: CGRect) -> CIVector {
        CIVector(x: extent.minX, y: extent.minY, z: extent.width, w: extent.height)
    }

    /// The person matte, or an empty one so a grade still works on the whole frame without it.
    private static func personMask(_ matte: PersonMatteFrame?, _ extent: CGRect) -> CIImage {
        matte?.image ?? CIImage(color: .black).cropped(to: extent)
    }

    /// Edge strength from a lightly blurred copy, so only shapes (not skin texture) register.
    private static func edges(_ image: CIImage, fraction: Double, intensity: Double) -> CIImage {
        let extent = image.extent
        let scale = min(1, 720 / max(extent.width, extent.height))
        let reduced = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let radius = min(reduced.extent.width, reduced.extent.height) * CGFloat(fraction)
        return reduced.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
            .applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: intensity])
            .cropped(to: reduced.extent)
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            .cropped(to: extent)
    }

    private static func highlights(_ image: CIImage, style: StudioStyle, spread: Double) -> CIImage {
        blur(image, fraction: spread, threshold: style == .dreamglass ? 0.46 : 0.34)
    }

    private static func blur(_ image: CIImage, fraction: Double, threshold: Double? = nil,
                             maximumDimension: CGFloat = 720) -> CIImage {
        let extent = image.extent
        let scale = min(1, maximumDimension / max(extent.width, extent.height))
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

    /// Where a body texture (patina, leaf seams) is pinned. It follows the body's center of mass,
    /// eased so the texture doesn't swim when an arm moves, and keeps a fixed scale for the frame size.
    private final class SubjectAnchor {
        private let lock = NSLock()
        private var point: CGPoint?
        private var frame = CGRect.null

        func texture(following center: CGPoint, in extent: CGRect) -> CIVector {
            lock.lock()
            defer { lock.unlock() }
            let scale = min(extent.width, extent.height)
            var next = center
            if let point = point, frame == extent, hypot(center.x - point.x, center.y - point.y) < scale * 0.4 {
                next = CGPoint(x: point.x + (center.x - point.x) * 0.25, y: point.y + (center.y - point.y) * 0.25)
            }
            point = next
            frame = extent
            return CIVector(x: next.x, y: next.y, z: scale)
        }
    }

    private static func makeKernel(_ name: String) -> CIColorKernel? {
        guard let library = ImageKernels.library else { return nil }
        return try? CIColorKernel(functionName: name, fromMetalLibraryData: library)
    }
}
