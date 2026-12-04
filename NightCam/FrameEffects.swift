import CoreImage

enum CameraFilter: String, CaseIterable, Identifiable {
    case original = "Original"
    case stageTan = "Stage Tan"
    case skinTone = "Skin Tone"
    case bodyOil = "Body Oil"
    case marbleStatue = "Marble Statue"
    case bronzeStatue = "Bronze Statue"
    case onyx = "Onyx"
    case blackGold = "Black Gold"
    case liquidChrome = "Liquid Chrome"
    case blockbuster = "Blockbuster"
    case colorPop = "Color Pop"
    case spartan = "Spartan"
    case goldenEra = "Golden Era"
    case crimson = "Crimson"
    case blackoutStudio = "Blackout Studio"
    case paparazziFlash = "Paparazzi Flash"
    case nightCity = "Night City"
    case blacklight = "Blacklight"
    case infraredFilm = "Infrared Film"
    case risograph = "Risograph"
    case hologram = "Hologram"
    case dreamglass = "Dreamglass"
    case anime = "Anime"
    case animeNegative = "Anime Negative"
    case neonInk = "Neon Ink"
    case softPortrait = "Soft Portrait"
    case mono = "Mono"
    case noir = "Noir"
    case sepia = "Sepia"
    case vivid = "Vivid"
    case vignette = "Vignette"
    case thermal = "Thermal"
    case posterize = "Posterize"
    case pixelate = "Pixelate"
    case fade = "Fade"
    case chrome = "Chrome"
    case instant = "Instant"

    var id: Self { self }
    static let studio = allCases.filter { $0.studioStyle != nil && !creative.contains($0) }
    static let creative: [Self] = [.anime, .animeNegative, .neonInk, .softPortrait]
    static let classic = allCases.filter { $0 != .original && !studio.contains($0) && !creative.contains($0) }

    var studioStyle: StudioStyle? {
        switch self {
        case .stageTan: return .stageTan
        case .bodyOil: return .bodyOil
        case .marbleStatue: return .marbleStatue
        case .bronzeStatue: return .bronzeStatue
        case .skinTone: return .skinTone
        case .onyx: return .onyx
        case .blackGold: return .blackGold
        case .blockbuster: return .blockbuster
        case .colorPop: return .colorPop
        case .spartan: return .spartan
        case .goldenEra: return .goldenEra
        case .crimson: return .crimson
        case .anime: return .anime
        case .blackoutStudio: return .blackoutStudio
        case .liquidChrome: return .liquidChrome
        case .paparazziFlash: return .paparazziFlash
        case .nightCity: return .nightCity
        case .blacklight: return .blacklight
        case .infraredFilm: return .infraredFilm
        case .risograph: return .risograph
        case .hologram: return .hologram
        case .dreamglass: return .dreamglass
        default: return nil
        }
    }

    func apply(to image: CIImage, effect: StudioTuning, personMatte: PersonMatteFrame?, grainPhase: Double) -> CIImage {
        switch self {
        case .stageTan, .skinTone, .bodyOil, .marbleStatue, .bronzeStatue, .onyx, .blackGold, .liquidChrome,
             .blockbuster, .colorPop, .spartan, .goldenEra, .crimson, .blackoutStudio, .anime,
             .paparazziFlash, .nightCity, .blacklight, .infraredFilm, .risograph, .hologram, .dreamglass:
            guard let style = studioStyle else { return image }
            return StudioLooks.apply(style, to: image, tuning: effect, personMatte: personMatte,
                                     grainPhase: grainPhase)
        case .original: return image
        case .animeNegative: return CreativeLooks.illustrate(image, negative: true)
        case .neonInk: return CreativeLooks.neon(image)
        case .softPortrait: return CreativeLooks.portrait(image)
        case .mono: return image.applyingFilter("CIPhotoEffectMono")
        case .noir: return image.applyingFilter("CIPhotoEffectNoir")
        case .sepia: return image.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: 0.85])
        case .vivid:
            return image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.45,
                                                                     kCIInputContrastKey: 1.12])
        case .vignette:
            return image.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 1.4, kCIInputRadiusKey: 1.5])
        case .thermal: return image.applyingFilter("CIThermal")
        case .posterize: return image.applyingFilter("CIColorPosterize", parameters: ["inputLevels": 5])
        case .pixelate:
            let extent = image.extent
            let scale = min(extent.width, extent.height) / 55
            return image.clampedToExtent().applyingFilter("CIPixellate", parameters: [
                kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY), kCIInputScaleKey: scale
            ]).cropped(to: extent)
        case .fade: return image.applyingFilter("CIPhotoEffectFade")
        case .chrome: return image.applyingFilter("CIPhotoEffectChrome")
        case .instant: return image.applyingFilter("CIPhotoEffectInstant")
        }
    }
}

struct LookTuning {
    var intensity = 1.0
    var saturation = 0.0
    var contrast = 0.0
    var warmth = 0.0
    var exposure = 0.0

    var hasColorAdjustment: Bool {
        saturation != 0 || contrast != 0 || warmth != 0 || exposure != 0
    }

    func apply(to image: CIImage) -> CIImage {
        var output = image
        if exposure != 0 {
            output = output.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure])
        }
        if warmth != 0 {
            let offset = CGFloat(warmth)
            output = output.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1 + offset * 0.22, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1 + offset * 0.025, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1 - offset * 0.30, w: 0)
            ])
        }
        if saturation != 0 || contrast != 0 {
            output = output.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1 + saturation,
                kCIInputContrastKey: 1 + contrast * 0.40
            ])
        }
        return output
    }
}

struct CameraLook {
    var filter = CameraFilter.original
    var tuning = LookTuning()
    private var studioTuning = [StudioStyle: StudioTuning]()

    var effectTuning: StudioTuning {
        get {
            guard let style = filter.studioStyle else { return StudioTuning() }
            return studioTuning[style] ?? style.defaultTuning
        }
        set {
            if let style = filter.studioStyle { studioTuning[style] = newValue }
        }
    }

    var isNeutral: Bool {
        (filter == .original || tuning.intensity == 0) && !tuning.hasColorAdjustment
    }

    var needsPersonMatte: Bool {
        tuning.intensity > 0 && filter.studioStyle?.usesPersonMatte == true
    }

    func applyToStill(_ image: CIImage) -> CIImage {
        let matte = needsPersonMatte ? PersonMatte(quality: .accurate).mask(for: image) : nil
        return apply(to: image, personMatte: matte)
    }

    func apply(to image: CIImage, personMatte: PersonMatteFrame?, grainPhase: Double = 0) -> CIImage {
        let extent = image.extent
        var output = image
        if filter != .original, tuning.intensity > 0 {
            let styled = filter.apply(to: image, effect: effectTuning, personMatte: personMatte,
                                      grainPhase: grainPhase).cropped(to: extent)
            output = tuning.intensity == 1 ? styled : image.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: styled, kCIInputTimeKey: tuning.intensity
            ])
        }
        return tuning.apply(to: output).cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }
}

