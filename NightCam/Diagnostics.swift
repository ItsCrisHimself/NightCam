import Foundation

/// Remembers what NightCam was doing so an unexpected exit can be explained on the next launch.
/// Everything stays on the phone.
enum Diagnostics {
    private static let stepKey = "diagnostics.step"
    private static let openKey = "diagnostics.open"
    private static let exceptionKey = "diagnostics.exception"

    /// Call once at launch. Returns a message if the previous run ended while NightCam was on screen.
    static func start() -> String? {
        let defaults = UserDefaults.standard
        var report: String?
        if defaults.bool(forKey: openKey) {
            let step = defaults.string(forKey: stepKey) ?? "unknown"
            report = "NightCam closed unexpectedly while: \(step)"
            if let exception = defaults.string(forKey: exceptionKey) {
                report?.append("\n\(exception)")
            }
        }
        defaults.removeObject(forKey: exceptionKey)
        defaults.set(false, forKey: openKey)
        NSSetUncaughtExceptionHandler { exception in
            let reason = "\(exception.name.rawValue): \(exception.reason ?? "no reason given")"
            UserDefaults.standard.set(String(reason.prefix(400)), forKey: "diagnostics.exception")
            UserDefaults.standard.synchronize()
        }
        return report
    }

    static func setOnScreen(_ onScreen: Bool) {
        UserDefaults.standard.set(onScreen, forKey: openKey)
    }

    static func step(_ text: String) {
        UserDefaults.standard.set(text, forKey: stepKey)
    }
}
