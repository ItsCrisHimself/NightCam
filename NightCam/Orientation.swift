import CoreImage
import CoreMotion
import UIKit

/// Which way the phone's top points. Camera frames arrive as a portrait phone shows them; a sideways
/// phone gets them turned upright, so effects, the clone and saved files see the room the right way up.
enum DeviceTurn: Equatable {
    case portrait, topLeft, topRight

    var isSideways: Bool { self != .portrait }

    /// The screen layout that matches this turn. Landscape right has the phone's top to the left.
    var interfaceMask: UIInterfaceOrientationMask {
        switch self {
        case .portrait: return .portrait
        case .topLeft: return .landscapeRight
        case .topRight: return .landscapeLeft
        }
    }

    init(interface orientation: UIInterfaceOrientation) {
        switch orientation {
        case .landscapeRight: self = .topLeft
        case .landscapeLeft: self = .topRight
        default: self = .portrait
        }
    }

    /// Turns a frame, as a portrait screen shows it, so the room is the right way up.
    func upright(_ image: CIImage) -> CIImage {
        switch self {
        case .portrait: return image
        case .topLeft: return Self.quarterTurn(image, clockwise: false)
        case .topRight: return Self.quarterTurn(image, clockwise: true)
        }
    }

    /// Turns an upright frame back to how a portrait screen shows it.
    func onScreen(_ image: CIImage) -> CIImage {
        switch self {
        case .portrait: return image
        case .topLeft: return Self.quarterTurn(image, clockwise: true)
        case .topRight: return Self.quarterTurn(image, clockwise: false)
        }
    }

    /// Converts a point on the screen laid out for this turn (fractions, origin top-left) to the same
    /// point on a portrait screen, which is how the camera's focus point is set.
    func portraitPoint(_ point: CGPoint) -> CGPoint {
        switch self {
        case .portrait: return point
        case .topLeft: return CGPoint(x: 1 - point.y, y: point.x)
        case .topRight: return CGPoint(x: point.y, y: 1 - point.x)
        }
    }

    // Exact quarter turns that keep whole-pixel bounds starting at the origin.
    private static func quarterTurn(_ image: CIImage, clockwise: Bool) -> CIImage {
        let extent = image.extent
        let atOrigin = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let turn = clockwise
            ? CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: extent.width)
            : CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: extent.height, ty: 0)
        return atOrigin.transformed(by: turn)
    }
}

/// Reads which way the phone stands from gravity, so it works even with rotation lock on.
final class TiltWatcher {
    private let motion = CMMotionManager()
    private(set) var turn = DeviceTurn.portrait
    var onChange: ((DeviceTurn) -> Void)?

    func start() {
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        motion.accelerometerUpdateInterval = 0.2
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self = self, let gravity = data?.acceleration else { return }
            // Flat on a table or near 45 degrees keeps the current turn.
            var next = self.turn
            if abs(gravity.x) > 0.55, abs(gravity.x) > abs(gravity.y) + 0.25 {
                next = gravity.x < 0 ? .topLeft : .topRight
            } else if abs(gravity.y) > 0.55, abs(gravity.y) > abs(gravity.x) + 0.25 {
                next = .portrait
            }
            guard next != self.turn else { return }
            self.turn = next
            self.onChange?(next)
        }
    }
}

/// Turns the whole app with the phone, including what screen mirroring sends to a TV. The app picks
/// the layout itself from gravity, so it turns even with rotation lock on, like the Camera app.
enum InterfaceRotation {
    private(set) static var mask = UIInterfaceOrientationMask.portrait

    static func follow(_ turn: DeviceTurn) {
        let wanted = turn.interfaceMask
        guard wanted != mask else { return }
        mask = wanted
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: wanted)) { _ in }
        }
    }
}

final class NightCamAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        InterfaceRotation.mask
    }
}

extension TorsoReshapeSettings {
    /// Frame fractions stretch when the frame is wide, so a sideways frame converts the target to keep the
    /// same size on your body. The position follows your hips, since the portrait placement doesn't apply.
    func turnedSideways(for size: CGSize) -> TorsoReshapeSettings {
        var body = self
        guard body.mode == .manual, size.width > 0, size.height > 0 else { return body }
        let ratio = size.height / size.width
        body.manual.followHips = true
        body.manual.width *= Double(ratio)
        body.manual.height /= Double(ratio)
        body.manual.followOffset = CGPoint(x: body.manual.followOffset.x * ratio, y: body.manual.followOffset.y / ratio)
        return body
    }
}

extension AbsSettings {
    func turnedSideways(for size: CGSize) -> AbsSettings {
        var sixPack = self
        guard size.width > 0, size.height > 0 else { return sixPack }
        let ratio = size.height / size.width
        sixPack.followHips = true
        sixPack.width *= Double(ratio)
        sixPack.height /= Double(ratio)
        sixPack.followOffset = CGPoint(x: sixPack.followOffset.x * ratio, y: sixPack.followOffset.y / ratio)
        return sixPack
    }
}
