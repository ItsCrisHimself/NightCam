import SwiftUI

enum CameraMode: String, CaseIterable, Identifiable {
    case photo = "Photo"
    case video = "Video"
    case lidar = "LiDAR"
    case longExposure = "Long Exposure"

    var id: Self { self }
    var recordsVideo: Bool { self == .video || self == .lidar }
    var supportsReshape: Bool { self == .photo || self == .video }
}

enum CameraLens: CGFloat, CaseIterable, Identifiable {
    case ultraWide = 0.5
    case wide = 1
    case telephoto = 3

    var id: Self { self }

    var label: String {
        switch self {
        case .ultraWide: return "0.5×"
        case .wide: return "1×"
        case .telephoto: return "3×"
        }
    }
}

enum CameraActivity: Equatable {
    case configuring, ready, unavailable, takingPhoto, startingVideo, recording, saving
    case preparingExposure, exposing(Int)

    var canConfigure: Bool { self == .ready || self == .unavailable }

    var isExposing: Bool {
        switch self {
        case .preparingExposure, .exposing: return true
        default: return false
        }
    }
}

struct CameraInfo {
    var front = false
    var lenses = [CameraLens]()
    var zoom: CGFloat = 1
    /// The zoom range of the camera in use, as the Camera app shows it (0.5� is the ultra wide).
    var minZoom: CGFloat = 1
    var maxZoom: CGFloat = 1
    var supportsFarFocus = false
}

enum CameraEvent {
    case activity(CameraActivity)
    case camera(CameraInfo)
    case frameSize(CGSize)
    case depthReading(LidarReading)
    case torsoTracking(TorsoTrackingStatus)
    case followedWaist(CGPoint?)
    case clone(CloneStatus)
    case notice(String, isError: Bool)
}

enum TorsoTrackingStatus: Equatable {
    case off, searching, tracking, unavailable
}

enum CameraFailure: LocalizedError {
    case cameraUnavailable, cameraPermission, microphonePermission, microphoneUnavailable
    case photoPermission, photoProcessing, videoSetup, videoWriting, emptyVideo, saveFailed
    case exposureUnavailable, exposureNoFrames, exposureProcessing
    case lidarUnavailable, lidarProcessing, lidarNoFrames
    case cloneFailed

    var errorDescription: String? {
        switch self {
        case .cameraUnavailable: return "The camera is unavailable. Reopen NightCam to try again."
        case .cameraPermission: return "Allow camera access for NightCam in Settings."
        case .microphonePermission: return "Allow microphone access for NightCam in Settings to record video."
        case .microphoneUnavailable: return "NightCam couldn't start the microphone."
        case .photoPermission: return "Allow NightCam to add to Photos in Settings."
        case .photoProcessing: return "NightCam couldn't process the photo."
        case .videoSetup: return "NightCam couldn't start the video encoder."
        case .videoWriting: return "NightCam couldn't finish the recording."
        case .emptyVideo: return "No video with sound was captured. Try recording for longer."
        case .saveFailed: return "NightCam couldn't save to Photos."
        case .exposureUnavailable: return "Manual exposure is unavailable on this camera. Try the 1× rear camera."
        case .exposureNoFrames: return "The camera didn't deliver a long-exposure frame. Try again."
        case .exposureProcessing: return "NightCam couldn't process the exposure stack."
        case .lidarUnavailable: return "This camera doesn't support depth capture."
        case .lidarProcessing: return "NightCam couldn't render the LiDAR view."
        case .lidarNoFrames: return "NightCam hasn't received a LiDAR frame yet."
        case .cloneFailed: return "NightCam couldn't record your clone. Stand fully in view and try again."
        }
    }
}

enum ViewfinderFraming: Equatable {
    case fill, fit

    func imageFrame(imageSize: CGSize, viewSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGRect(origin: .zero, size: viewSize)
        }
        let horizontal = viewSize.width / imageSize.width
        let vertical = viewSize.height / imageSize.height
        let scale = self == .fill ? max(horizontal, vertical) : min(horizontal, vertical)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGRect(x: (viewSize.width - width) / 2, y: (viewSize.height - height) / 2,
                      width: width, height: height)
    }
}

