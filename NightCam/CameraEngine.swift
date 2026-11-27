import AVFoundation
import CoreImage
import Metal

final class CameraEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                          AVCaptureAudioDataOutputSampleBufferDelegate {
    let metalDevice = MTLCreateSystemDefaultDevice()
    let frames = PreviewFrames()
    var onEvent: ((CameraEvent) -> Void)?

    private let queue = DispatchQueue(label: "com.nightcam.camera", qos: .userInitiated)
    private let exportQueue = DispatchQueue(label: "com.nightcam.export", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private lazy var context = metalDevice.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false]) }
        ?? CIContext(options: [.cacheIntermediates: false])

    // The capture queue owns the session, its delegates, and all capture state.
    private var observerTokens = [NSObjectProtocol]()
    private var input: AVCaptureDeviceInput?
    private var backCameras = [CameraLens: AVCaptureDevice]()
    private var mode = CameraMode.photo
    private var activity = CameraActivity.configuring {
        didSet { if activity != oldValue { emit(.activity(activity)) } }
    }
    private var foreground = true
    private var wantsFront = false
    private var backLens = CameraLens.wide
    private var rawZoomAt1x: CGFloat = 1
    private var frameSize: CGSize = .zero
    private var photoCapture: PhotoCapture?
    private var recording: VideoRecorder?
    private var audioSettings: [String: Any]?
    private var startTicket: UUID?
    private var effects = FrameEffects()

    override init() {
        super.init()
        videoOutput.setSampleBufferDelegate(self, queue: queue)
        videoOutput.alwaysDiscardsLateVideoFrames = true
        audioOutput.setSampleBufferDelegate(self, queue: queue)
        let notifications: [Notification.Name] = [AVCaptureSession.wasInterruptedNotification,
                                                   AVCaptureSession.interruptionEndedNotification,
                                                   AVCaptureSession.runtimeErrorNotification]
        observerTokens = notifications.map { name in
            NotificationCenter.default.addObserver(forName: name, object: session, queue: nil) { [weak self] note in
                self?.queue.async { [weak self] in self?.handleSessionNotification(note.name) }
            }
        }
    }

    deinit {
        for observer in observerTokens { NotificationCenter.default.removeObserver(observer) }
    }

    func start() {
        queue.async { [self] in
            guard foreground, input == nil, activity.canConfigure || activity == .configuring else { return }
            checkCameraPermission()
        }
    }

    func setForeground(_ active: Bool) {
        queue.async { [self] in
            guard active != foreground else { return }
            foreground = active
            if active {
                checkCameraPermission()
            } else {
                if activity == .recording { stopVideo() }
                if activity == .startingVideo { cancelVideoStart() }
                if session.isRunning { session.stopRunning() }
                frames.store(nil)
                if activity == .ready { activity = .unavailable }
            }
        }
    }

    func changeMode(_ mode: CameraMode) {
        queue.async { [self] in
            guard activity.canConfigure, foreground, mode != self.mode else { return }
            self.mode = mode
            activity = .configuring
            checkCameraPermission()
        }
    }

    func flip() {
        queue.async { [self] in
            guard activity == .ready else { return }
            wantsFront.toggle()
            do { try configure() }
            catch {
                wantsFront.toggle()
                recoverConfiguration(after: error)
            }
        }
    }

    func selectLens(_ lens: CameraLens) {
        queue.async { [self] in
            guard activity == .ready, !wantsFront, backCameras[lens] != nil else { return }
            let previous = backLens
            backLens = lens
            if input?.device.isVirtualDevice == true || previous == lens {
                applyZoom(lens.rawValue)
            } else {
                do { try configure() }
                catch {
                    backLens = previous
                    recoverConfiguration(after: error)
                }
            }
        }
    }

    func zoom(_ value: CGFloat) {
        queue.async { [self] in
            guard activity == .ready || activity == .recording else { return }
            applyZoom(value)
        }
    }

    func setEffects(_ effects: FrameEffects) {
        queue.async { [self] in self.effects = effects }
    }

    func focus(at point: CGPoint) {
        queue.async { [self] in
            guard activity == .ready || activity == .recording, let device = input?.device else { return }
            let sensorPoint = CGPoint(x: point.y, y: wantsFront ? point.x : 1 - point.x)
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = sensorPoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = sensorPoint
                    device.exposureMode = .continuousAutoExposure
                }
            } catch { report(error) }
        }
    }

    func shutter() {
        queue.async { [self] in
            if activity == .recording { stopVideo(); return }
            if activity == .startingVideo { cancelVideoStart(); return }
            guard activity == .ready, foreground, session.isRunning else { return }
            switch mode {
            case .photo:
                activity = .takingPhoto
                CaptureMedia.authorize { [weak self] allowed in
                    self?.queue.async { [weak self] in self?.takePhoto(authorized: allowed) }
                }
            case .video:
                requestVideoStart()
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard foreground, session.isRunning, !session.isInterrupted else { return }
        if output === audioOutput {
            do { try recording?.appendAudio(sampleBuffer) }
            catch { failVideo(error) }
            return
        }
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = effects.apply(to: CIImage(cvPixelBuffer: pixels))
        if frameSize != image.extent.size {
            frameSize = image.extent.size
            emit(.frameSize(frameSize))
        }
        frames.store(image)

        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard timestamp.isNumeric else { return }
        do {
            if activity == .startingVideo, recording == nil, let settings = audioSettings {
                recording = try VideoRecorder(size: image.extent.size, firstTime: timestamp, audioSettings: settings)
                startTicket = nil
                activity = .recording
            }
            try recording?.appendVideo(image, at: timestamp, context: context)
        } catch { failVideo(error) }
    }

    private func checkCameraPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            if let input = input, session.inputs.contains(where: { $0 === input }), activity != .configuring {
                if !session.isRunning { session.startRunning() }
                if activity == .unavailable { restoreReady() }
            } else {
                configureOrReport()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                self?.queue.async { [weak self] in
                    guard let self = self, self.foreground else { return }
                    if allowed { self.configureOrReport() }
                    else { self.cameraFailed(CameraFailure.cameraPermission) }
                }
            }
        default:
            cameraFailed(CameraFailure.cameraPermission)
        }
    }

    private func configureOrReport() {
        do { try configure() }
        catch { cameraFailed(error) }
    }

    private func recoverConfiguration(after error: Error) {
        configureOrReport()
        if activity == .ready { report(error) }
    }

    private func configure() throws {
        activity = .configuring
        if session.isRunning { session.stopRunning() }
        frames.store(nil)
        frameSize = .zero
        audioSettings = nil
        backCameras = [
            .ultraWide: AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back),
            .wide: AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            .telephoto: AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        ].compactMapValues { $0 }

        let back = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
            ?? backCameras[backLens] ?? backCameras[.wide]
        let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        guard metalDevice != nil, let device = wantsFront ? front : back else {
            throw CameraFailure.cameraUnavailable
        }

        try installCaptureDevices(device)
        if wantsFront {
            rawZoomAt1x = 1
        } else if device.isVirtualDevice,
                  let wideIndex = device.constituentDevices.firstIndex(where: { $0.deviceType == .builtInWideAngleCamera }),
                  wideIndex > 0, device.virtualDeviceSwitchOverVideoZoomFactors.indices.contains(wideIndex - 1) {
            rawZoomAt1x = CGFloat(device.virtualDeviceSwitchOverVideoZoomFactors[wideIndex - 1].doubleValue)
        } else {
            let lens = backCameras.first { $0.value.uniqueID == device.uniqueID }?.key ?? .wide
            rawZoomAt1x = 1 / lens.rawValue
        }

        session.startRunning()
        guard session.isRunning else { throw CameraFailure.cameraUnavailable }
        applyZoom(wantsFront ? 1 : backLens.rawValue)
        activity = .ready
    }

    private func installCaptureDevices(_ device: AVCaptureDevice) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        for existing in session.inputs { session.removeInput(existing) }
        for existing in session.outputs { session.removeOutput(existing) }
        input = nil
        let cameraInput = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(cameraInput) else { throw CameraFailure.cameraUnavailable }
        session.addInput(cameraInput)

        let preferredPreset: AVCaptureSession.Preset = mode == .photo ? .photo : .hd1920x1080
        session.sessionPreset = session.canSetSessionPreset(preferredPreset) ? preferredPreset : .high
        guard session.canAddOutput(videoOutput) else { throw CameraFailure.cameraUnavailable }
        session.addOutput(videoOutput)
        videoOutput.automaticallyConfiguresOutputBufferDimensions = false
        videoOutput.deliversPreviewSizedOutputBuffers = mode == .photo
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        orient(videoOutput.connection(with: .video))

        if mode == .photo {
            guard session.canAddOutput(photoOutput) else { throw CameraFailure.cameraUnavailable }
            session.addOutput(photoOutput)
            orient(photoOutput.connection(with: .video))
        }
        input = cameraInput
    }

    private func orient(_ connection: AVCaptureConnection?) {
        guard let connection = connection else { return }
        if #available(iOS 17.0, *) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
        } else if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = wantsFront
        }
    }

    private func applyZoom(_ zoom: CGFloat) {
        guard zoom.isFinite, let device = input?.device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let rawZoom = zoom * rawZoomAt1x
            let minimum = max(1, device.minAvailableVideoZoomFactor)
            let maximum = max(minimum, min(device.maxAvailableVideoZoomFactor, 15 * rawZoomAt1x))
            device.videoZoomFactor = min(max(rawZoom, minimum), maximum)
            emit(.camera(CameraInfo(front: wantsFront, lenses: CameraLens.allCases.filter { backCameras[$0] != nil },
                                    zoom: device.videoZoomFactor / rawZoomAt1x)))
        } catch { report(error) }
    }

    private func takePhoto(authorized: Bool) {
        guard activity == .takingPhoto else { return }
        guard authorized else { noticeAndReturn(CameraFailure.photoPermission); return }
        guard foreground, session.isRunning, !session.isInterrupted, photoOutput.connection(with: .video) != nil else {
            noticeAndReturn(CameraFailure.cameraUnavailable)
            return
        }
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        settings.photoQualityPrioritization = .balanced
        let renderer = context
        let captureEffects = effects
        let capture = PhotoCapture { [weak self] result in
            guard let self = self else { return }
            self.queue.async { self.photoCapture = nil }
            self.exportQueue.async {
                do {
                    let data = try result.get()
                    guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
                        throw CameraFailure.photoProcessing
                    }
                    CaptureMedia.saveImage(captureEffects.apply(to: image), context: renderer) {
                        self.saved("Photo saved", error: $0)
                    }
                } catch { self.saved("Photo saved", error: error) }
            }
        }
        photoCapture = capture
        photoOutput.capturePhoto(with: settings, delegate: capture)
    }

    private func requestVideoStart() {
        activity = .startingVideo
        let ticket = UUID()
        startTicket = ticket
        CaptureMedia.authorize { [weak self] allowed in
            guard let self = self else { return }
            if !allowed {
                self.queue.async {
                    guard self.startTicket == ticket else { return }
                    self.failVideo(CameraFailure.photoPermission)
                }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                self.queue.async { self.prepareVideo(authorized: granted, ticket: ticket) }
            }
        }
    }

    private func prepareVideo(authorized: Bool, ticket: UUID) {
        guard startTicket == ticket, foreground, session.isRunning, !session.isInterrupted else { return }
        guard authorized else { failVideo(CameraFailure.microphonePermission); return }
        do {
            try addMicrophone()
            guard let settings = audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) else {
                throw CameraFailure.microphoneUnavailable
            }
            audioSettings = settings
            queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self = self, self.startTicket == ticket else { return }
                self.failVideo(CameraFailure.videoSetup)
            }
        } catch { failVideo(error) }
    }

    private func addMicrophone() throws {
        guard !session.outputs.contains(where: { $0 === audioOutput }) else { return }
        guard let microphone = AVCaptureDevice.default(for: .audio) else { throw CameraFailure.microphoneUnavailable }
        let microphoneInput = try AVCaptureDeviceInput(device: microphone)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(microphoneInput) else { throw CameraFailure.microphoneUnavailable }
        session.addInput(microphoneInput)
        guard session.canAddOutput(audioOutput) else {
            session.removeInput(microphoneInput)
            throw CameraFailure.microphoneUnavailable
        }
        session.addOutput(audioOutput)
    }

    private func stopVideo() {
        guard let recorder = recording else { return }
        recording = nil
        audioSettings = nil
        activity = .saving
        recorder.finish { [weak self] result in
            switch result {
            case let .success(url):
                CaptureMedia.save(url, type: .video) { self?.saved("Video saved", error: $0) }
            case let .failure(error): self?.saved("Video saved", error: error)
            }
        }
    }

    private func failVideo(_ error: Error) {
        recording?.cancel()
        recording = nil
        cancelVideoStart()
        report(error)
    }

    private func cancelVideoStart() {
        audioSettings = nil
        startTicket = nil
        restoreReady()
    }

    private func handleSessionNotification(_ name: Notification.Name) {
        if name == AVCaptureSession.interruptionEndedNotification {
            if foreground, activity == .unavailable { checkCameraPermission() }
            return
        }
        if activity == .recording { stopVideo() }
        if activity == .startingVideo { cancelVideoStart() }
        frames.store(nil)
        if activity == .ready { activity = .unavailable }
        if foreground { emit(.notice("Camera interrupted", isError: true)) }
    }

    private func saved(_ message: String, error: Error?) {
        queue.async { [self] in
            restoreReady()
            if let error = error { report(error) }
            else { emit(.notice(message, isError: false)) }
        }
    }

    private func restoreReady() {
        activity = foreground && session.isRunning && !session.isInterrupted ? .ready : .unavailable
    }

    private func cameraFailed(_ error: Error) {
        activity = .unavailable
        report(error)
    }

    private func noticeAndReturn(_ error: Error) {
        restoreReady()
        report(error)
    }

    private func report(_ error: Error) { emit(.notice(error.localizedDescription, isError: true)) }

    private func emit(_ event: CameraEvent) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }
}
