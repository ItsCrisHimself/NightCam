import CoreImage
import CoreImage.CIFilterBuiltins

enum CameraFilter: String, CaseIterable, Identifiable {
    case original = "Original"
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

    func apply(to image: CIImage) -> CIImage {
        switch self {
        case .original: return image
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

enum CameraDistortion: String, CaseIterable, Identifiable {
    case off = "No Distortion"
    case bump = "Bump"
    case pinch = "Pinch"
    case twirl = "Twirl"
    case vortex = "Vortex"
    case glass = "Glass Lozenge"
    case kaleidoscope = "Kaleidoscope"

    var id: Self { self }

    func apply(to image: CIImage, center: CGPoint) -> CIImage {
        guard self != .off else { return image }
        let extent = image.extent
        let point = CGPoint(x: extent.minX + center.x * extent.width, y: extent.maxY - center.y * extent.height)
        let shortSide = min(extent.width, extent.height)
        let source = image.clampedToExtent()
        var parameters: [String: Any] = [kCIInputCenterKey: CIVector(cgPoint: point),
                                        kCIInputRadiusKey: shortSide * 0.37]
        let filterName: String
        switch self {
        case .off: return image
        case .bump:
            filterName = "CIBumpDistortion"
            parameters[kCIInputScaleKey] = 0.55
        case .pinch:
            filterName = "CIPinchDistortion"
            parameters[kCIInputScaleKey] = 0.63
        case .twirl:
            filterName = "CITwirlDistortion"
            parameters[kCIInputAngleKey] = 2.4
        case .vortex:
            filterName = "CIVortexDistortion"
            parameters[kCIInputAngleKey] = 6.0
        case .glass:
            let filter = CIFilter.glassLozenge()
            filter.inputImage = source
            filter.point0 = CGPoint(x: point.x - shortSide * 0.12, y: point.y)
            filter.point1 = CGPoint(x: point.x + shortSide * 0.12, y: point.y)
            filter.radius = Float(shortSide * 0.14)
            filter.refraction = 1.7
            return filter.outputImage?.cropped(to: extent) ?? image
        case .kaleidoscope:
            filterName = "CIKaleidoscope"
            parameters.removeValue(forKey: kCIInputRadiusKey)
            parameters["inputCount"] = 6
            parameters[kCIInputAngleKey] = 0.25
        }
        return source.applyingFilter(filterName, parameters: parameters).cropped(to: extent)
    }
}

struct FrameEffects {
    var filter = CameraFilter.original
    var distortion = CameraDistortion.off
    var center = CGPoint(x: 0.5, y: 0.5)

    func apply(to image: CIImage) -> CIImage {
        let extent = image.extent
        let effected = filter.apply(to: distortion.apply(to: image, center: center))
        return effected.cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }
}

