import CoreImage

enum ImageKernels {
    static let library: Data? = {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib") else { return nil }
        return try? Data(contentsOf: url)
    }()
}

enum CreativeLooks {
    private static let animeKernel = makeKernel("animeLook")
    private static let neonKernel = makeKernel("neonLook")
    private static let portraitKernel = makeKernel("portraitLook")

    static func illustrate(_ image: CIImage, negative: Bool) -> CIImage {
        illustrationDetail(from: image) { paint, outlines in
            if let result = animeKernel?.apply(extent: paint.extent,
                                               arguments: [paint, outlines, negative ? 1.0 : 0.0]) {
                return result
            }
            let comic = paint.applyingFilter("CIComicEffect")
            return negative ? comic.applyingFilter("CIColorInvert") : comic
        }
    }

    static func neon(_ image: CIImage) -> CIImage {
        illustrationDetail(from: image) { paint, outlines in
            let glow = outlines.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [
                kCIInputRadiusKey: max(1.5, min(paint.extent.width, paint.extent.height) * 0.006)
            ]).cropped(to: paint.extent)
            if let result = neonKernel?.apply(extent: paint.extent, arguments: [paint, outlines, glow]) {
                return result
            }
            return outlines.applyingFilter("CIFalseColor", parameters: [
                "inputColor0": CIColor(red: 0.027, green: 0.014, blue: 0.09),
                "inputColor1": CIColor(red: 0.35, green: 0.94, blue: 1)
            ])
        }
    }

    static func portrait(_ image: CIImage) -> CIImage {
        let extent = image.extent
        let softened = denoise(image, noise: 0.075, sharpness: 0.13)
        let softenedDetail = softened.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [
            kCIInputRadiusKey: max(1, min(extent.width, extent.height) * 0.0024)
        ]).cropped(to: extent)
        return portraitKernel?.apply(extent: extent, arguments: [image, softenedDetail]) ?? softened
    }

    private static func illustrationDetail(from image: CIImage, combine: (CIImage, CIImage) -> CIImage) -> CIImage {
        let size = image.extent.size
        guard size.width > 0, size.height > 0 else { return image }
        let scale = min(1, 1152 / max(size.width, size.height))
        let working = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let paint = denoise(working, noise: 0.058, sharpness: 0.12)
        let outlines = paint.clampedToExtent().applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
            .applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 1.65]).cropped(to: working.extent)
        return combine(paint, outlines).cropped(to: working.extent)
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            .cropped(to: image.extent)
    }

    private static func denoise(_ image: CIImage, noise: Double, sharpness: Double) -> CIImage {
        image.clampedToExtent().applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": noise, "inputSharpness": sharpness
        ]).cropped(to: image.extent)
    }

    private static func makeKernel(_ name: String) -> CIColorKernel? {
        guard let library = ImageKernels.library else { return nil }
        return try? CIColorKernel(functionName: name, fromMetalLibraryData: library)
    }
}
