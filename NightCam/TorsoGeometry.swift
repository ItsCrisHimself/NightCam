import CoreGraphics

enum TorsoProfile: String, CaseIterable, Identifiable {
    case auto = "Auto"
    case bellyLeft = "Belly left"
    case bellyRight = "Belly right"

    var id: Self { self }

    var direction: Double {
        switch self {
        case .auto: return 0
        case .bellyLeft: return -1
        case .bellyRight: return 1
        }
    }
}

struct TorsoReshapeSettings {
    var strength = 0.0
    var manual = ManualTorsoTarget()

    var isFollowingHips: Bool { strength > 0 && manual.followHips }
}

struct ManualTorsoTarget {
    static let widthRange = 0.16...0.76
    static let heightRange = 0.07...0.50
    static let guideToWaistRatio: CGFloat = 1.30

    var center = CGPoint(x: 0.5, y: 0.57)
    var width = 0.44
    var height = 0.23
    var profile = TorsoProfile.auto
    var followHips = true
    var followOffset = CGPoint.zero

    static func waistRadius(in guide: CGRect) -> CGFloat { guide.width / (2 * guideToWaistRatio) }

    // UI coordinates start at the top-left; sizes are fractions of the camera frame.
    func guide(in frame: CGRect, following followedCenter: CGPoint? = nil) -> CGRect {
        let width = CGFloat(min(Self.widthRange.upperBound, max(Self.widthRange.lowerBound, self.width)))
        let height = CGFloat(min(Self.heightRange.upperBound, max(Self.heightRange.lowerBound, self.height)))
        let centerX = followedCenter?.x ?? min(1 - width / 2, max(width / 2, center.x))
        let centerY = followedCenter?.y ?? min(1 - height / 2, max(height / 2, center.y))
        return CGRect(x: frame.minX + (centerX - width / 2) * frame.width,
                      y: frame.minY + (centerY - height / 2) * frame.height,
                      width: width * frame.width, height: height * frame.height)
    }
}
