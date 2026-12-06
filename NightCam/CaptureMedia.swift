import AVFoundation
import CoreImage
import Photos

enum CaptureMedia {
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static func authorize(_ complete: @escaping (Bool) -> Void) {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited: complete(true)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                complete(status == .authorized || status == .limited)
            }
        default: complete(false)
        }
    }

    static func saveImage(_ image: CIImage, context: CIContext, complete: @escaping (Error?) -> Void) {
        let url = temporaryFile(extension: "jpg")
        do {
            try context.writeJPEGRepresentation(of: image, to: url, colorSpace: colorSpace, options: [:])
            save(url, type: .photo, complete: complete)
        } catch {
            try? FileManager.default.removeItem(at: url)
            complete(error)
        }
    }

    static func saveJPEG(_ data: Data, complete: @escaping (Error?) -> Void) {
        let url = temporaryFile(extension: "jpg")
        do {
            try data.write(to: url, options: .atomic)
            save(url, type: .photo, complete: complete)
        } catch { complete(error) }
    }

    static func save(_ url: URL, type: PHAssetResourceType, complete: @escaping (Error?) -> Void) {
        PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: type, fileURL: url, options: nil)
        } completionHandler: { success, error in
            try? FileManager.default.removeItem(at: url)
            complete(success ? nil : (error ?? CameraFailure.saveFailed))
        }
    }

    static func temporaryFile(extension suffix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(suffix)
    }
}

final class VideoRecorder {
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let url: URL
    private let bounds: CGRect
    private let start: CMTime
    private var lastVideo = CMTime.invalid
    private var lastAudio = CMTime.invalid

    init(size: CGSize, firstTime: CMTime, audioSettings: [String: Any]) throws {
        let width = Int(size.width)
        let height = Int(size.height)
        bounds = CGRect(origin: .zero, size: size)
        start = firstTime
        url = CaptureMedia.temporaryFile(extension: "mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video),
              writer.canApply(outputSettings: audioSettings, forMediaType: .audio) else {
            throw CameraFailure.videoSetup
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        video.expectsMediaDataInRealTime = true
        audio.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        guard writer.canAdd(video), writer.canAdd(audio) else { throw CameraFailure.videoSetup }
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: url)
            throw writer.error ?? CameraFailure.videoSetup
        }
        writer.startSession(atSourceTime: start)
    }

    func appendVideo(_ image: CIImage, at time: CMTime, context: CIContext) throws {
        try checkStatus()
        guard time.isNumeric, time >= start, !lastVideo.isValid || time > lastVideo,
              video.isReadyForMoreMediaData else { return }
        guard let pool = adaptor.pixelBufferPool else { throw CameraFailure.videoWriting }
        let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 8] as CFDictionary
        var pixelBuffer: CVPixelBuffer?
        let result = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &pixelBuffer)
        if result == kCVReturnWouldExceedAllocationThreshold { return }
        guard result == kCVReturnSuccess, let pixelBuffer = pixelBuffer else { throw CameraFailure.videoWriting }
        context.render(image, to: pixelBuffer, bounds: bounds, colorSpace: CaptureMedia.colorSpace)
        guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
            throw writer.error ?? CameraFailure.videoWriting
        }
        lastVideo = time
    }

    /// A frame that's already drawn at the recording's size goes in as it is.
    func appendVideo(_ pixels: CVPixelBuffer, at time: CMTime, context: CIContext) throws {
        guard CVPixelBufferGetWidth(pixels) == Int(bounds.width), CVPixelBufferGetHeight(pixels) == Int(bounds.height),
              CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA else {
            let image = CIImage(cvPixelBuffer: pixels, options: [.colorSpace: CaptureMedia.colorSpace])
            try appendVideo(image, at: time, context: context)
            return
        }
        try checkStatus()
        guard time.isNumeric, time >= start, !lastVideo.isValid || time > lastVideo,
              video.isReadyForMoreMediaData else { return }
        guard adaptor.append(pixels, withPresentationTime: time) else {
            throw writer.error ?? CameraFailure.videoWriting
        }
        lastVideo = time
    }

    func appendAudio(_ buffer: CMSampleBuffer) throws {
        try checkStatus()
        let time = CMSampleBufferGetPresentationTimeStamp(buffer)
        guard time.isNumeric, time >= start, !lastAudio.isValid || time > lastAudio,
              audio.isReadyForMoreMediaData else { return }
        guard audio.append(buffer) else { throw writer.error ?? CameraFailure.videoWriting }
        lastAudio = time
    }

    func finish(_ complete: @escaping (Result<URL, Error>) -> Void) {
        guard writer.status == .writing, lastVideo.isValid, lastAudio.isValid else {
            let error = writer.error ?? CameraFailure.emptyVideo
            cancel()
            complete(.failure(error))
            return
        }
        video.markAsFinished()
        audio.markAsFinished()
        writer.finishWriting { [self] in
            if writer.status == .completed {
                complete(.success(url))
            } else {
                try? FileManager.default.removeItem(at: url)
                complete(.failure(writer.error ?? CameraFailure.videoWriting))
            }
        }
    }

    func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }

    private func checkStatus() throws {
        guard writer.status == .writing else { throw writer.error ?? CameraFailure.videoWriting }
    }
}

final class PhotoCapture: NSObject, AVCapturePhotoCaptureDelegate {
    private let complete: (Result<Data, Error>) -> Void
    private var result: Result<Data, Error> = .failure(CameraFailure.photoProcessing)

    init(complete: @escaping (Result<Data, Error>) -> Void) {
        self.complete = complete
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        if let error = error {
            result = .failure(error)
        } else if let data = photo.fileDataRepresentation() {
            result = .success(data)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        complete(error.map { .failure($0) } ?? result)
    }
}

