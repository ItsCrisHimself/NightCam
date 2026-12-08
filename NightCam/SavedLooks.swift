import Foundation

/// A filter with all its sliders, saved under a name so it can be picked again in one tap.
struct SavedLook: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var filter: String
    var intensity: Double
    var saturation: Double
    var contrast: Double
    var warmth: Double
    var exposure: Double
    var amount: Double
    var palette: Double
    var detail: Double
    var metalFinish: String
    var tanTone: String
    var vascularDetail: Double

    init(name: String, look: CameraLook) {
        self.name = name
        filter = look.filter.rawValue
        intensity = look.tuning.intensity
        saturation = look.tuning.saturation
        contrast = look.tuning.contrast
        warmth = look.tuning.warmth
        exposure = look.tuning.exposure
        let effect = look.effectTuning
        amount = effect.amount
        palette = effect.palette
        detail = effect.detail
        metalFinish = effect.metalFinish.rawValue
        tanTone = effect.tanTone.rawValue
        vascularDetail = effect.vascularDetail
    }

    /// `look` switched to this filter with its saved sliders. Nil if the filter no longer exists.
    func applied(to look: CameraLook) -> CameraLook? {
        guard let saved = CameraFilter(rawValue: filter) else { return nil }
        var result = look
        result.filter = saved
        result.tuning.intensity = intensity
        result.tuning.saturation = saturation
        result.tuning.contrast = contrast
        result.tuning.warmth = warmth
        result.tuning.exposure = exposure
        if saved.studioStyle != nil {
            var effect = result.effectTuning
            effect.amount = amount
            effect.palette = palette
            effect.detail = detail
            effect.metalFinish = MetalFinish(rawValue: metalFinish) ?? effect.metalFinish
            effect.tanTone = TanTone(rawValue: tanTone) ?? effect.tanTone
            effect.vascularDetail = vascularDetail
            result.effectTuning = effect
        }
        return result
    }

    /// Whether `look` is exactly this saved filter, so the menu can tick it.
    func matches(_ look: CameraLook) -> Bool {
        var current = SavedLook(name: name, look: look)
        current.id = id
        return current == self
    }
}

/// Saved filters live on the phone only, in the app's settings.
enum SavedLooks {
    private static let key = "savedLooks"

    static func load() -> [SavedLook] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let looks = try? JSONDecoder().decode([SavedLook].self, from: data) else { return [] }
        return looks
    }

    static func store(_ looks: [SavedLook]) {
        guard let data = try? JSONEncoder().encode(looks) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
