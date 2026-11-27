import CoreImage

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
        let extent = image.extent
        return filtered(image).cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }

    private func filtered(_ image: CIImage) -> CIImage {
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

