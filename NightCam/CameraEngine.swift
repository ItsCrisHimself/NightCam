import AVFoundation
import CoreImage
import Metal

/// What the zoom queue needs to zoom a camera without touching the camera queue's state.
private struct ZoomCamera {
    let device: AVCaptureDevice
    let rawAt1x: CGFloat
    let front: Bool
    let lenses: [CameraLens]
}

final class CameraEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                          AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureDataOutputSynchronizerDelegate {
    let metalDevice = MTLCreateSystemDefaultDevice()
    let frames = PreviewFrames()
    var onEvent: ((CameraEvent) -> Void)?

    private let queue = DispatchQueue(label: "com.nightcam.camera", qos: .userInitiated)
    private let exportQueue = DispatchQueue(label: "com.nightcam.export", qos: .userInitiated)
    // Synchronized depth arrives here and hops to the capture queue, so session changes made on the
    // capture queue (stop recording, switch camera) never wait on a depth callback stuck behind them.
    private let depthQueue = DispatchQueue(label: "com.nightcam.depth", qos: .userInitiated)
    private let depthGate = NSLock()
    private var depthBusy = false
    private let session = AVCaptureSession()
    // Recreated for every camera setup: an output left over from an earlier depth synchronizer
    // can stop delivering frames to a new one.
    private var videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var depthOutput = AVCaptureDepthDataOutput()
    private lazy var context = metalDevice.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false]) }
        ?? CIContext(options: [.cacheIntermediates: false])

    // The capture queue owns the session, its delegates, and all capture state.
    private var observerTokens = [NSObjectProtocol]()
    private var input: AVCaptureDeviceInput?
    private var microphoneInput: AVCaptureDeviceInput?
    private var backCameras = [CameraLens: AVCaptureDevice]()
    private var mode = CameraMode.photo
    private var activity = CameraActivity.configuring {
        didSet {
            guard activity != oldValue else { return }
            emit(.activity(activity))
            pcLink.setStatus(linkStatus)
            updateZoomCamera()
        }
    }
    /// Zoom runs on its own queue, so the slider and pinch answer at once even while 4K frames keep the
    /// camera queue busy. Only the newest zoom asked for is applied.
    private let zoomQueue = DispatchQueue(label: "com.nightcam.zoom", qos: .userInteractive)
    /// Guards the two below.
    private let zoomLock = NSLock()
    /// The camera the slider zooms, set by the camera queue while zooming is allowed; nil otherwise.
    private var zoomCamera: ZoomCamera?
    private var requestedZoom: CGFloat?
    /// The picture for NightCam Viewer on a computer, over the USB cable only.
    private let pcLink = PCLink()
    private var foreground = true
    private var waitingForCameraPermission = false
    private var wantsFront = false
    /// Video runs at 4K instead of 1080p, for the recording and NightCam Viewer.
    private var fullResolution = false
    private var backLens = CameraLens.wide
    private var rawZoomAt1x: CGFloat = 1
    private var frameSize: CGSize = .zero
    private var photoCapture: PhotoCapture?
    private var recording: VideoRecorder?
    private var audioSettings: [String: Any]?
    private var depthSynchronizer: AVCaptureDataOutputSynchronizer?
    private var lidar = LidarSettings()
    private let lidarBodyEffects = LidarBodyEffects()
    private let lidarDepthView = LidarDepthView()
    private let depthSmoother = DepthSmoother()
    private var latestDepth: (frame: DepthFrame, time: Double)?
    private var pressureObservation: NSKeyValueObservation?
    /// The frame rate the camera was slowed to because the phone is warm.
    private var pressureFrameRate: Int32?
    /// When the camera was last slowed, so it isn't sped up again right away.
    private var pressureSlowedAt = 0.0
    private var pressureRecheck = false
    /// A phone right at the limit would otherwise switch frame rates every few seconds, and each switch
    /// makes the picture hitch.
    private static let pressureHold = 20.0
    private var configureGeneration = 0
    /// Frames until the camera's settings are next noted for the lag measurements.
    private var infoCountdown = 0
    /// Whether the last frame followed your hips, so turning the waist back on starts the search over.
    private var followedHipsLastFrame = false
    private var lidarFramesArrived = false
    private var lidarRestarted = false
    private var lastDepthFrame = 0.0
    private var nextDepthReading = 0.0
    private var depthReading = LidarReading.waiting {
        didSet { if depthReading != oldValue { emit(.depthReading(depthReading)) } }
    }
    private var startTicket: UUID?
    private var look = CameraLook()
    private var liveMatte: PersonMatte?
    private var reshape = TorsoReshapeSettings()
    private var retouch = RetouchSettings()
    private let faceFinder = FaceFinder()
    private lazy var hipFollower = HipFollower(captureQueue: queue)
    private var followedWaist: CGPoint?
    private var torsoTracking = TorsoTrackingStatus.off {
        didSet { if torsoTracking != oldValue { emit(.torsoTracking(torsoTracking)) } }
    }
    private var exposureSettings = LongExposureSettings()
    private var exposure: ExposureRun?
    private var requestedTurn = DeviceTurn.portrait
    private var exposureTurn = DeviceTurn.portrait
    private var appliedTurn = DeviceTurn.portrait
    private var uprightPool: (pool: CVPixelBufferPool, size: CGSize)?
    /// While recording or streaming, each finished frame is drawn here once and shared.
    private let drawQueue = DispatchQueue(label: "com.nightcam.draw", qos: .userInitiated)
    /// Its own context, so drawing there never shares Core Image's locks with the camera queue's drawing.
    private lazy var drawContext = metalDevice.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false]) }
        ?? CIContext(options: [.cacheIntermediates: false])
    private var drawPool: (pool: CVPixelBufferPool, size: CGSize)?
    private var analysisPool: (pool: CVPixelBufferPool, size: CGSize)?
    /// Frames drawn at once. More than this and new frames are skipped instead of waited for.
    private static let maxDraws = 2
    /// Guards the two below, which the draw queue also touches.
    private let drawLock = NSLock()
    private var drawsInFlight = 0
    private var drawGeneration = 0
    /// Whether the last frame went through the draw queue. Camera queue only.
    private var publishedShared = false
    private var cloneSettings = CloneSettings()
    private var cloneCountdown: DispatchSourceTimer?
    private var cloneCapturing = false
    private var cloneCaptureStart: Double?
    private var cloneWriter: CloneWriter?
    /// Clone frames are drawn and saved here, so recording a clone never holds up the camera queue.
    private let cloneQueue = DispatchQueue(label: "com.nightcam.clone", qos: .userInitiated)
    private lazy var cloneContext = metalDevice.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false]) }
        ?? CIContext(options: [.cacheIntermediates: false])
    /// Guards cloneFramesPending, which the clone queue also touches.
    private let cloneLock = NSLock()
    private var cloneFramesPending = 0
    /// Clones are kept at 1080p at most: 4K clones were too much to save and play back live. They're
    /// scaled up to fit a 4K picture.
    private static let cloneLongSide: CGFloat = 1920
    /// 4K is for the recording and NightCam Viewer; the phone's own preview is worked on at this size.
    private static let previewLongSide: CGFloat = 1920
    /// Placed clones, oldest first. Newer clones stand in front of older ones.
    private var clonePlayers = [ClonePlayer]()
    private var cloneGeneration = 0
    private var cloneStatus = CloneStatus.none {
        didSet {
            guard cloneStatus != oldValue else { return }
            emit(.clone(cloneStatus))
            pcLink.setStatus(linkStatus)
        }
    }

    override init() {
        super.init()
        // Once a second, what the phone did goes to NightCam Viewer (when it's connected), which logs it on the
        // PC so a stall can be traced.
        PerfMeter.shared.start { [weak self] report in self?.pcLink.sendStats(report) }
        videoOutput.setSampleBufferDelegate(self, queue: queue)
        videoOutput.alwaysDiscardsLateVideoFrames = true
        audioOutput.setSampleBufferDelegate(self, queue: queue)
        let notifications: [Notification.Name] = [AVCaptureSession.wasInterruptedNotification,
                                                   AVCaptureSession.interruptionEndedNotification,
                                                   AVCaptureSession.runtimeErrorNotification]
        observerTokens = notifications.map { name in
            NotificationCenter.default.addObserver(forName: name, object: session, queue: nil) { [weak self] note in
                let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int)
                    .flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
                let noteName = note.name
                self?.queue.async { [weak self] in self?.handleSessionNotification(noteName, reason: reason) }
            }
        }
    }

    deinit {
        for observer in observerTokens { NotificationCenter.default.removeObserver(observer) }
    }

    func start() {
        pcLink.start()
        queue.async { [self] in
            guard foreground, input == nil, activity == .configuring, !waitingForCameraPermission else { return }
            checkCameraPermission()
        }
    }

    func retry() {
        queue.async { [self] in
            guard foreground, activity == .unavailable else { return }
            activity = .configuring
            checkCameraPermission()
        }
    }

    func setForeground(_ active: Bool) {
        queue.async { [self] in
            guard active != foreground else { return }
            foreground = active
            if active {
                pcLink.start()
                checkCameraPermission()
            } else {
                pcLink.stop()
                if activity == .recording { stopVideo() }
                if activity == .startingVideo { cancelVideoStart() }
                if activity.isExposing { endExposure(save: false) }
                stopClonePrompts()
                if session.isRunning { session.stopRunning() }
                discardDrawnFrames()
                frames.store(nil)
                liveMatte = nil
                resetDepthReading()
                resetTorsoTracking()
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

    /// Switches Video between 1080p and 4K. The camera restarts at the new size, which removes placed clones.
    func setFullResolution(_ on: Bool) {
        queue.async { [self] in
            guard on != fullResolution else { return }
            fullResolution = on
            guard mode == .video, activity == .ready else { return }
            do { try configure() }
            catch {
                fullResolution = !on
                recoverConfiguration(after: error)
            }
        }
    }

    /// Saves the current LiDAR view as a photo. Works while recording too.
    func captureStill() {
        queue.async { [self] in
            guard mode == .lidar, activity == .ready || activity == .recording, let image = frames.current() else { return }
            Diagnostics.step("saving a LiDAR photo")
            let renderer = context
            CaptureMedia.authorize { [weak self] allowed in
                guard let self = self else { return }
                guard allowed else {
                    self.queue.async { self.report(CameraFailure.photoPermission) }
                    return
                }
                self.exportQueue.async {
                    CaptureMedia.saveImage(image, context: renderer) { error in
                        self.queue.async {
                            if let error = error { self.report(error) }
                            else { self.emit(.notice("Photo saved", isError: false)) }
                        }
                    }
                }
            }
        }
    }

    func zoom(_ value: CGFloat) {
        zoomLock.lock()
        let scheduled = requestedZoom != nil
        requestedZoom = value
        zoomLock.unlock()
        guard !scheduled else { return }
        zoomQueue.async { [weak self] in self?.applyRequestedZoom() }
    }

    func setLook(_ look: CameraLook) {
        queue.async { [self] in
            self.look = look
            if !look.needsPersonMatte, !(mode == .lidar && lidar.display.isBodyEffect) { liveMatte = nil }
        }
    }

    /// Looks for you afresh, after the waist's place or size is reset.
    func restartHipSearch() {
        queue.async { [self] in
            if reshape.strength > 0 { resetTorsoTracking() }
        }
    }

    func setRetouch(_ settings: RetouchSettings) {
        queue.async { [self] in
            retouch = settings
            if !settings.isOn { faceFinder.reset() }
        }
    }

    func setLidar(_ settings: LidarSettings) {
        queue.async { [self] in
            if mode == .lidar, depthSynchronizer != nil {
                if lidar.filtersDepth != settings.filtersDepth {
                    depthOutput.isFilteringEnabled = settings.filtersDepth
                }
                if lidar.display != settings.display { resetDepthReading() }
            }
            lidar = settings
        }
    }

    func setReshape(_ settings: TorsoReshapeSettings) {
        queue.async { [self] in
            let wasFollowing = reshape.isFollowingHips
            reshape = settings
            if wasFollowing != settings.isFollowingHips || settings.strength == 0 && torsoTracking == .unavailable {
                resetTorsoTracking()
            }
        }
    }

    func setTurn(_ turn: DeviceTurn) {
        queue.async { [self] in requestedTurn = turn }
    }

    func setClone(_ settings: CloneSettings) {
        queue.async { [self] in cloneSettings = settings }
    }

    /// Counts down, then records you for the clone's length. Clones already placed stay and play along.
    func startClone() {
        queue.async { [self] in
            guard mode == .video, activity == .ready, foreground, session.isRunning,
                  cloneCountdown == nil, !cloneCapturing, cloneStatus != .saving,
                  clonePlayers.count < CloneSettings.maxClones else { return }
            guard CloneKernels.isAvailable else { report(CameraFailure.cloneFailed); return }
            Diagnostics.step("counting down to record clone \(clonePlayers.count + 1)")
            runCloneCountdown(cloneSettings.delay, status: CloneStatus.countdown) { [weak self] in
                guard let self = self else { return }
                guard self.mode == .video, self.activity == .ready, self.foreground, self.session.isRunning else {
                    self.cloneStatus = self.idleCloneStatus
                    return
                }
                Diagnostics.step("recording a clone")
                // The placed clones start over with you, so whatever you do with them lines up again when
                // a recording starts them all together.
                self.clonePlayers.forEach { $0.restart(once: true) }
                self.cloneCapturing = true
                self.cloneCaptureStart = nil
                self.cloneStatus = .capturing(self.cloneSettings.length)
            }
        }
    }

    func removeLastClone() {
        queue.async { [self] in
            dropCloneCapture()
            if let last = clonePlayers.popLast() { try? FileManager.default.removeItem(at: last.clip.url) }
            loopClones()
            cloneStatus = idleCloneStatus
        }
    }

    func removeAllClones() {
        queue.async { [self] in clearClones() }
    }

    func setExposureSettings(_ settings: LongExposureSettings) {
        queue.async { [self] in
            let changedFocus = settings.farFocus != exposureSettings.farFocus
            exposureSettings = settings
            if changedFocus, mode == .longExposure, activity == .ready { updateFarFocus() }
        }
    }

    func focus(at point: CGPoint) {
        queue.async { [self] in
            guard activity == .ready || activity == .recording, let device = input?.device else { return }
            if mode == .longExposure, exposureSettings.farFocus, device.isLockingFocusWithCustomLensPositionSupported {
                return
            }
            let front = input?.device.position == .front
            let sensorPoint = CGPoint(x: point.y, y: front ? point.x : 1 - point.x)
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
            if activity.isExposing { endExposure(save: false); return }
            // During a clone countdown or capture, the shutter cancels it.
            if cloneCountdown != nil || cloneCapturing { stopClonePrompts(); return }
            guard activity == .ready, foreground, session.isRunning else { return }
            switch mode {
            case .photo:
                activity = .takingPhoto
                CaptureMedia.authorize { [weak self] allowed in
                    self?.queue.async { [weak self] in self?.takePhoto(authorized: allowed) }
                }
            case .video where !clonePlayers.isEmpty:
                // With clones placed, recording counts down first so you can walk into place.
                runCloneCountdown(cloneSettings.delay, status: CloneStatus.recordCountdown) { [weak self] in
                    guard let self = self else { return }
                    self.cloneStatus = self.idleCloneStatus
                    guard self.mode == .video, self.activity == .ready, self.foreground, self.session.isRunning else { return }
                    self.requestVideoStart()
                }
            case .video, .lidar:
                requestVideoStart()
            case .longExposure:
                requestExposure()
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
        guard mode != .lidar, let cameraPixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let workStarted = ProcessInfo.processInfo.systemUptime
        PerfMeter.shared.count("camera.frames")
        defer { PerfMeter.shared.time("camera.work", since: workStarted) }
        let cameraImage = CIImage(cvPixelBuffer: cameraPixels)
        updateFrameSize(cameraImage.extent.size)
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if let run = exposure, let adjustedTime = run.adjustedTime, timestamp.isNumeric,
           !adjustedTime.isNumeric || timestamp >= adjustedTime {
            stackFrame(cameraImage, run: run)
            return
        }
        if mode == .longExposure, activity == .saving || exposure?.deadline != nil { return }
        // A sideways phone gets an upright, wide frame, so body tracking, the clone and the saved video
        // all see the room the right way up. The screen stays portrait, so it's turned back to show.
        var turn = frameTurn()
        var source = cameraImage
        var pixels: CVPixelBuffer? = cameraPixels
        // A 4K frame is turned without drawing a copy, so the camera queue never waits on a 4K drawing.
        let large = max(cameraImage.extent.width, cameraImage.extent.height) > 2000
        if turn.isSideways {
            if large {
                source = turn.upright(cameraImage)
                pixels = nil
            } else if let upright = turnedUpright(cameraImage, turn: turn) {
                source = upright.image
                pixels = upright.pixels
            } else {
                turn = .portrait
            }
        }
        // 4K is for the recording and NightCam Viewer. The phone's own preview is worked on at 1080p, which
        // keeps zoom, buttons, settings and the clone quick.
        // When the phone is hot, the viewer gets HD too: drawing every 4K frame was what pushed a hot phone
        // past the time it has for each frame, so the picture froze and stuttered.
        if large, recording == nil, activity != .startingVideo, !pcLink.isConnected || pressureFrameRate != nil {
            source = Self.fitted(source, longSide: Self.previewLongSide)
            pixels = nil
        }
        // Sideways, the waist follows your hips and keeps the size it had on your body.
        let body = turn.isSideways ? reshape.turnedSideways(for: source.extent.size) : reshape
        let following = mode.supportsReshape && body.isFollowingHips
        // Turning the waist (or Follow hips) back on looks for you afresh, so a reset really starts over.
        // Sideways always follows your hips, so this is checked here and not only when a setting changes.
        if following != followedHipsLastFrame {
            followedHipsLastFrame = following
            if following { resetTorsoTracking() }
        }
        let cloning = mode == .video && (cloneCapturing || !clonePlayers.isEmpty)
        let retouching = mode.supportsReshape && retouch.isOn && Retouch.isAvailable
        // Finding you, your hips and your face uses a smaller copy of a 4K frame.
        let analyzes = following || cloning || retouching || look.needsPersonMatte
        let analysis = analyzes ? analysisPixels(source, pixels: pixels) : nil
        var hips: HipFollower.Update?
        if following, let analysis = analysis {
            hips = hipFollower.update(analysis, aspect: Double(source.extent.height / source.extent.width),
                                      preferred: CGPoint(x: body.manual.center.x, y: body.manual.center.y + 0.035))
        }
        let warp = mode.supportsReshape && body.strength > 0
            ? waistWarp(hips: hips, settings: body, sideways: turn.isSideways) : nil
        let shaped = warp.flatMap { $0(source) } ?? source
        // Vision finds you in the same small camera picture every frame (switching between sizes stalled it),
        // and the waist edit is applied to what it found, so the matte still fits the edited you.
        var matte = personMatte(for: look, image: source, pixels: analysis, required: cloning || retouching)
        if let warp = warp, let found = matte, let warped = warp(found.image) {
            matte = PersonMatteFrame(image: warped, pixels: found.pixels)
        }
        // Clear skin and body hair come before the clone and the filter, so both of you get them under any filter.
        let retouched = retouching
            ? Retouch.apply(retouch, to: shaped, matte: matte,
                            faces: analysis.map {
                                faceFinder.faces(in: $0, extent: shaped.extent, at: ProcessInfo.processInfo.systemUptime)
                            } ?? [])
            : shaped
        // The clone is stored with its body edits but before the filter, so the filter is applied once to
        // both of you together.
        if cloneCapturing { captureClone(retouched, matte: matte, at: timestamp) }
        var scene = retouched
        var filterMatte = look.needsPersonMatte ? matte : nil
        if mode == .video, !clonePlayers.isEmpty {
            // A recording starts every clone from its beginning and plays each once.
            if activity == .startingVideo, recording == nil, audioSettings != nil {
                clonePlayers.forEach { $0.restart(once: true) }
            }
            if timestamp.isNumeric, let clones = stackedClones(at: timestamp.seconds, size: retouched.extent.size),
               let placed = CloneKernels.composite(retouched, clone: clones, liveMatte: matte) {
                scene = placed
                if let matte = matte, look.needsPersonMatte { filterMatte = CloneKernels.bothPeople(matte, clone: clones) }
            }
        }
        infoCountdown -= 1
        if infoCountdown <= 0 {
            infoCountdown = 30
            PerfMeter.shared.setInfo([
                "mode": mode.rawValue,
                "camera": "\(Int(cameraImage.extent.width))x\(Int(cameraImage.extent.height))",
                "worked": "\(Int(source.extent.width))x\(Int(source.extent.height))",
                "sideways": turn.isSideways,
                "clones": clonePlayers.count,
                "cloneCapturing": cloneCapturing,
                "recording": recording != nil,
                "viewer": pcLink.isConnected,
                "followHips": following,
                "retouch": retouching,
                "filter": look.filter.rawValue,
                "strength": (reshape.strength * 100).rounded() / 100,
                "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled,
                "fps": Int(pressureFrameRate ?? 30),
                "pressure": input?.device.systemPressureState.level.rawValue ?? "none"
            ])
        }
        publishFrame(look.apply(to: scene, personMatte: filterMatte, grainPhase: grainPhase(at: timestamp)),
                     timestamp: timestamp, turn: turn)
    }

    /// Frames the camera threw away, and why, for the lag measurements.
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard output === videoOutput else { return }
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason,
                                     attachmentModeOut: nil) as? String
        if reason == (kCMSampleBufferDroppedFrameReason_FrameWasLate as String) {
            PerfMeter.shared.count("camera.droppedLate")
        } else if reason == (kCMSampleBufferDroppedFrameReason_OutOfBuffers as String) {
            PerfMeter.shared.count("camera.droppedNoBuffers")
        } else {
            PerfMeter.shared.count("camera.droppedOther")
        }
    }

    /// The waist edit for this frame, applied the same way to the picture and to the person matte. Nil when
    /// there's nothing to change.
    private func waistWarp(hips: HipFollower.Update?, settings: TorsoReshapeSettings,
                           sideways: Bool) -> ((CIImage) -> CIImage?)? {
        guard settings.isFollowingHips else {
            guard TorsoWarp.isManualAvailable else {
                torsoTracking = .unavailable
                return nil
            }
            torsoTracking = .off
            PerfMeter.shared.count("waist.fixed")
            return { TorsoWarp.applyManual(to: $0, settings: settings) }
        }
        guard TorsoWarp.isManualAvailable, let hips = hips else {
            torsoTracking = .unavailable
            PerfMeter.shared.count("waist.none")
            return nil
        }
        let center = hips.anchor?.target(offset: settings.manual.followOffset)
        // Only the portrait guide shows where the waist is. Sideways nothing does, so the screen isn't
        // redrawn every frame for it.
        setFollowedWaist(sideways ? nil : center)
        torsoTracking = hips.status
        guard let center = center else {
            PerfMeter.shared.count("waist.none")
            return nil
        }
        let visibility = hips.visibility
        // For the lag log: where the waist edit is, how strong, and how big (fractions of the frame).
        PerfMeter.shared.count("waist.on")
        PerfMeter.shared.sample("waist.x", Double(center.x))
        PerfMeter.shared.sample("waist.y", Double(center.y))
        PerfMeter.shared.sample("waist.amount", settings.strength * visibility)
        PerfMeter.shared.sample("waist.width", settings.manual.width)
        PerfMeter.shared.sample("waist.height", settings.manual.height)
        return { TorsoWarp.applyManual(to: $0, settings: settings, following: center, visibility: visibility) }
    }

    /// Photo, Video and LiDAR turn their frames upright when the phone is sideways. The turn holds while
    /// recording or capturing a clone, so every frame of a file has the same size.
    private func frameTurn() -> DeviceTurn {
        guard mode != .longExposure else { return .portrait }
        if recording == nil, activity != .startingVideo, !cloneCapturing, appliedTurn != requestedTurn {
            appliedTurn = requestedTurn
            resetTorsoTracking()
        }
        return appliedTurn
    }

    private func turnedUpright(_ image: CIImage, turn: DeviceTurn) -> (image: CIImage, pixels: CVPixelBuffer)? {
        let upright = turn.upright(image)
        let size = upright.extent.size
        if uprightPool?.size != size {
            uprightPool = nil
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created) == kCVReturnSuccess,
                  let pool = created else { return nil }
            uprightPool = (pool, size)
        }
        var buffer: CVPixelBuffer?
        guard let pool = uprightPool?.pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let pixels = buffer else { return nil }
        context.render(upright, to: pixels, bounds: CGRect(origin: .zero, size: size), colorSpace: CaptureMedia.colorSpace)
        return (CIImage(cvPixelBuffer: pixels, options: [.colorSpace: CaptureMedia.colorSpace]), pixels)
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput synchronizedDataCollection: AVCaptureSynchronizedDataCollection) {
        // Runs on depthQueue. Drop the frame if the previous one is still being drawn.
        depthGate.lock()
        let busy = depthBusy
        depthBusy = true
        depthGate.unlock()
        guard !busy else { return }
        queue.async { [self] in
            defer {
                depthGate.lock()
                depthBusy = false
                depthGate.unlock()
            }
            processDepth(synchronizedDataCollection, from: synchronizer)
        }
    }

    private func processDepth(_ synchronizedDataCollection: AVCaptureSynchronizedDataCollection,
                              from synchronizer: AVCaptureDataOutputSynchronizer) {
        guard mode == .lidar, synchronizer === depthSynchronizer, foreground, session.isRunning,
              !session.isInterrupted else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let video = synchronizedDataCollection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
              !video.sampleBufferWasDropped,
              let pixels = CMSampleBufferGetImageBuffer(video.sampleBuffer) else {
            if now - lastDepthFrame > 0.6 { depthReading = .waiting }
            return
        }
        lidarFramesArrived = true
        let turn = frameTurn()
        let source = CIImage(cvPixelBuffer: pixels)
        let portrait = source.extent.width > source.extent.height ? source.oriented(.right) : source
        let bounds = portrait.extent
        let cameraImage = portrait.transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        let timestamp = CMSampleBufferGetPresentationTimeStamp(video.sampleBuffer)
        let synchronizedDepth = synchronizedDataCollection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData
        if let fresh = synchronizedDepth.flatMap({ $0.depthDataWasDropped ? nil : $0.depthData }),
           let frame = depthSmoother.update(fresh) {
            latestDepth = (frame, now)
        }
        // Reuse the last depth briefly when the sensor skips a frame so the overlay doesn't blink.
        let depth = latestDepth.flatMap { now - $0.time < 0.25 ? $0.frame : nil }
        let front = input?.device.position == .front
        if lidar.display.isBodyEffect {
            let matte = personMatte(for: look, image: cameraImage, pixels: portrait === source ? pixels : nil,
                                    required: depth != nil && lidar.effectOpacity > 0)
            let base = look.apply(to: cameraImage, personMatte: matte, grainPhase: grainPhase(at: timestamp))
            let rendered = depth.map { lidarBodyEffects.render($0, video: base, person: matte, settings: lidar, at: now) } ?? base
            updateFrameSize(cameraImage.extent.size)
            publishFrame(turn.upright(front ? mirrored(rendered) : rendered), timestamp: timestamp, turn: turn)
            return
        }
        guard let depth = depth else {
            if now - lastDepthFrame > 0.6 { depthReading = .waiting }
            if now - lastDepthFrame > 1 {
                updateFrameSize(cameraImage.extent.size)
                publishFrame(turn.upright(front ? mirrored(cameraImage) : cameraImage), timestamp: timestamp, turn: turn)
            }
            return
        }
        let readsDistance = now >= nextDepthReading
        guard let rendered = lidarDepthView.render(depth, video: cameraImage, settings: lidar,
                                                   readsDistance: readsDistance, at: now) else { return }
        lastDepthFrame = now
        if readsDistance {
            nextDepthReading = now + 0.18
            depthReading = rendered.reading
        }
        updateFrameSize(cameraImage.extent.size)
        publishFrame(turn.upright(front ? mirrored(rendered.image) : rendered.image), timestamp: timestamp, turn: turn)
    }

    // The front depth camera is captured unmirrored so depth and color stay aligned, then flipped for a selfie view.
    private func mirrored(_ image: CIImage) -> CIImage {
        let extent = image.extent
        return image.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: extent.minX + extent.maxX, ty: 0))
    }

    private func updateFrameSize(_ size: CGSize) {
        guard frameSize != size else { return }
        frameSize = size
        emit(.frameSize(size))
    }

    private func resetDepthReading() {
        lastDepthFrame = 0
        nextDepthReading = 0
        depthReading = .waiting
        lidarBodyEffects.reset()
        lidarDepthView.reset()
        depthSmoother.reset()
        latestDepth = nil
    }

    private func personMatte(for look: CameraLook, image: CIImage, pixels: CVPixelBuffer? = nil,
                             required: Bool = false) -> PersonMatteFrame? {
        guard required || look.needsPersonMatte else { return nil }
        let matte = liveMatte ?? PersonMatte(quality: .balanced)
        liveMatte = matte
        let started = ProcessInfo.processInfo.systemUptime
        defer { PerfMeter.shared.time("matte", since: started) }
        return matte.mask(for: image, pixels: pixels)
    }

    private func grainPhase(at timestamp: CMTime) -> Double {
        timestamp.isNumeric ? floor(timestamp.seconds.truncatingRemainder(dividingBy: 60) * 120) : 0
    }

    /// `image` is upright and is what gets recorded. The preview turns it to suit the screen.
    ///
    /// While recording or streaming to a computer, the frame is drawn once on the draw queue and that one
    /// picture goes to the preview, the recording and the stream. The camera queue never waits for drawing:
    /// if two frames are still being drawn, the new one is skipped, so zoom, buttons and settings stay
    /// instant even when 4K drawing can't keep up.
    private func publishFrame(_ image: CIImage, timestamp: CMTime, turn: DeviceTurn = .portrait) {
        guard recording != nil || activity == .startingVideo || pcLink.isConnected else {
            if publishedShared {
                publishedShared = false
                discardDrawnFrames()
            }
            frames.store(image, turn: turn)
            return
        }
        publishedShared = true
        drawLock.lock()
        let busy = drawsInFlight >= Self.maxDraws
        if !busy { drawsInFlight += 1 }
        let generation = drawGeneration
        drawLock.unlock()
        guard !busy else {
            PerfMeter.shared.count("draw.skipped")
            return
        }
        guard let pixels = drawBuffer(for: image.extent) else {
            finishedDraw()
            return
        }
        let renderer = drawContext
        let bounds = image.extent
        let records = recording != nil || activity == .startingVideo
        drawQueue.async { [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            renderer.render(image, to: pixels, bounds: bounds, colorSpace: CaptureMedia.colorSpace)
            PerfMeter.shared.time("draw", since: started)
            self?.drawn(pixels, timestamp: timestamp, turn: turn, generation: generation, records: records)
        }
    }

    /// Runs on the draw queue. The preview and the stream take the frame right away; the recording takes it
    /// on the camera queue, in order.
    private func drawn(_ pixels: CVPixelBuffer, timestamp: CMTime, turn: DeviceTurn, generation: Int, records: Bool) {
        drawLock.lock()
        drawsInFlight = max(0, drawsInFlight - 1)
        guard generation == drawGeneration else {
            drawLock.unlock()
            return
        }
        frames.store(CIImage(cvPixelBuffer: pixels, options: [.colorSpace: CaptureMedia.colorSpace]), turn: turn)
        drawLock.unlock()
        pcLink.offer(pixels)
        // Only a frame being recorded goes back to the busy camera queue. Sending every one there held each
        // 4K picture until the camera got to it, which used up the pictures to draw into.
        guard records else { return }
        queue.async { [self] in
            let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
            record(at: timestamp, size: size) { recorder in
                try recorder.appendVideo(pixels, at: timestamp, context: context)
            }
        }
    }

    private func finishedDraw() {
        drawLock.lock()
        drawsInFlight = max(0, drawsInFlight - 1)
        drawLock.unlock()
    }

    /// Frames still being drawn won't be shown, for when the camera stops or changes.
    private func discardDrawnFrames() {
        drawLock.lock()
        drawGeneration += 1
        drawLock.unlock()
    }

    /// A smaller copy of a 4K frame for finding you, your hips and your face. Vision looks at a few hundred
    /// pixels anyway, so this only saves time.
    private func analysisPixels(_ image: CIImage, pixels: CVPixelBuffer?) -> CVPixelBuffer? {
        let extent = image.extent
        let longSide = max(extent.width, extent.height)
        if let pixels = pixels, longSide <= 2000 { return pixels }
        guard longSide >= 16, !extent.isInfinite else { return pixels }
        let fit = min(1, 1280 / longSide)
        let size = CGSize(width: (extent.width * fit).rounded(), height: (extent.height * fit).rounded())
        if analysisPool?.size != size {
            analysisPool = nil
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created) == kCVReturnSuccess,
                  let pool = created else { return pixels }
            analysisPool = (pool, size)
        }
        var buffer: CVPixelBuffer?
        guard let pool = analysisPool?.pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let small = buffer else { return pixels }
        let fitted = image.transformed(by: CGAffineTransform(a: size.width / extent.width, b: 0, c: 0, d: size.height / extent.height,
                                                             tx: -extent.minX * size.width / extent.width,
                                                             ty: -extent.minY * size.height / extent.height))
        context.render(fitted, to: small, bounds: CGRect(origin: .zero, size: size), colorSpace: CaptureMedia.colorSpace)
        return small
    }

    /// `image` scaled so its long side is `longSide`, at the origin.
    private static func fitted(_ image: CIImage, longSide: CGFloat) -> CIImage {
        let extent = image.extent
        let long = max(extent.width, extent.height)
        guard long > longSide else { return image }
        let fit = longSide / long
        return fitted(image, to: CGSize(width: (extent.width * fit).rounded(), height: (extent.height * fit).rounded()))
    }

    /// `image` stretched to exactly `size`, at the origin. Used where only the scale differs.
    private static func fitted(_ image: CIImage, to size: CGSize) -> CIImage {
        let extent = image.extent
        guard extent.size != size || extent.origin != .zero, extent.width > 0, extent.height > 0,
              !extent.isInfinite, size.width > 0, size.height > 0 else { return image }
        let scaleX = size.width / extent.width
        let scaleY = size.height / extent.height
        let transform = CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY,
                                          tx: -extent.minX * scaleX, ty: -extent.minY * scaleY)
        return image.clampedToExtent().transformed(by: transform).cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Starts the recording on its first frame, then adds each frame to it.
    private func record(at timestamp: CMTime, size: CGSize, append: (VideoRecorder) throws -> Void) {
        guard timestamp.isNumeric else { return }
        do {
            if activity == .startingVideo, recording == nil, let settings = audioSettings {
                recording = try VideoRecorder(size: size, firstTime: timestamp, audioSettings: settings)
                startTicket = nil
                activity = .recording
            }
            if let recording = recording { try append(recording) }
        } catch { failVideo(error) }
    }

    private func drawBuffer(for extent: CGRect) -> CVPixelBuffer? {
        guard !extent.isInfinite, extent.width >= 16, extent.height >= 16 else { return nil }
        let size = CGSize(width: extent.width.rounded(), height: extent.height.rounded())
        if drawPool?.size != size {
            drawPool = nil
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created) == kCVReturnSuccess,
                  let pool = created else { return nil }
            drawPool = (pool, size)
        }
        guard let pool = drawPool?.pool else { return nil }
        // The recording, the stream and the preview each hold a few frames. Past that, frames are drawn as before.
        let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 10] as CFDictionary
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &buffer) == kCVReturnSuccess else {
            return nil
        }
        return buffer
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
            guard !waitingForCameraPermission else { return }
            waitingForCameraPermission = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                self?.queue.async { [weak self] in
                    guard let self = self else { return }
                    self.waitingForCameraPermission = false
                    guard self.foreground else { return }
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
        Diagnostics.step("opening the \(mode.rawValue) camera (\(wantsFront ? "front" : "back"))")
        activity = .configuring
        configureGeneration += 1
        lidarFramesArrived = false
        clearClones()
        if session.isRunning { session.stopRunning() }
        input = nil
        discardDrawnFrames()
        frames.store(nil)
        liveMatte = nil
        frameSize = .zero
        resetDepthReading()
        resetTorsoTracking()
        audioSettings = nil
        backCameras = [
            .ultraWide: AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back),
            .wide: AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            .telephoto: AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        ].compactMapValues { $0 }

        guard metalDevice != nil else { throw CameraFailure.cameraUnavailable }
        if mode == .lidar {
            guard LidarDepthView.isAvailable else { throw CameraFailure.lidarProcessing }
            // Front uses the TrueDepth (Face ID) camera: denser depth at arm's length. Back uses LiDAR.
            let trueDepth = wantsFront ? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) : nil
            if let trueDepth = trueDepth, (try? installCaptureDevices(trueDepth)) != nil {
                // Front depth camera is ready.
            } else {
                guard let device = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) else {
                    throw CameraFailure.lidarUnavailable
                }
                try installCaptureDevices(device)
            }
            session.startRunning()
            guard session.isRunning else { throw CameraFailure.lidarUnavailable }
            emit(.camera(CameraInfo(front: input?.device.position == .front)))
            activity = .ready
            Diagnostics.step("using LiDAR mode (\(input?.device.position == .front ? "front" : "back") camera)")
            let generation = configureGeneration
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.checkLidarFrames(generation) }
            return
        }

        // Use physical lenses for manual exposure and focus. The virtual camera chooses its own lens.
        let triple = mode == .longExposure ? nil : AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
        let back = triple ?? backCameras[backLens] ?? backCameras[.wide]
        let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        guard let device = wantsFront ? front : back else {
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
        if wantsFront { applyZoom(1) }
        else { applyLens(backLens) }
        if mode != .longExposure, (try? device.lockForConfiguration()) != nil {
            setSteadyFrameRate(device)
            device.unlockForConfiguration()
            // A phone that's still hot after switching cameras stays slowed down.
            relievePressure(on: device)
        }
        if mode == .longExposure, exposureSettings.farFocus { updateFarFocus() }
        activity = .ready
        Diagnostics.step("using \(mode.rawValue) mode (\(wantsFront ? "front" : "back") camera)")
    }

    private func installCaptureDevices(_ device: AVCaptureDevice) throws {
        depthSynchronizer?.setDelegate(nil, queue: nil)
        depthSynchronizer = nil
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        for existing in session.inputs { session.removeInput(existing) }
        for existing in session.outputs { session.removeOutput(existing) }
        videoOutput = AVCaptureVideoDataOutput()
        videoOutput.alwaysDiscardsLateVideoFrames = true
        depthOutput = AVCaptureDepthDataOutput()
        pressureObservation = nil
        pressureFrameRate = nil
        input = nil
        microphoneInput = nil
        let cameraInput = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(cameraInput) else { throw CameraFailure.cameraUnavailable }
        session.addInput(cameraInput)

        let preferredPreset: AVCaptureSession.Preset
        switch mode {
        case .photo: preferredPreset = .photo
        case .video: preferredPreset = fullResolution ? .hd4K3840x2160 : .hd1920x1080
        case .longExposure: preferredPreset = .hd4K3840x2160
        case .lidar: preferredPreset = .inputPriority
        }
        if session.canSetSessionPreset(preferredPreset) {
            session.sessionPreset = preferredPreset
        } else if mode != .lidar, session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        } else {
            throw CameraFailure.cameraUnavailable
        }
        if mode == .lidar { try LidarFormats.configure(device) }
        guard session.canAddOutput(videoOutput) else { throw CameraFailure.cameraUnavailable }
        session.addOutput(videoOutput)
        videoOutput.automaticallyConfiguresOutputBufferDimensions = false
        videoOutput.deliversPreviewSizedOutputBuffers = mode == .photo
        videoOutput.videoSettings = mode == .lidar ? [:] : [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        orient(videoOutput.connection(with: .video), mirrored: mode != .lidar && wantsFront)

        if mode == .photo {
            guard session.canAddOutput(photoOutput) else { throw CameraFailure.cameraUnavailable }
            session.addOutput(photoOutput)
            orient(photoOutput.connection(with: .video), mirrored: wantsFront)
        }
        if mode == .lidar {
            guard session.canAddOutput(depthOutput) else { throw CameraFailure.lidarUnavailable }
            session.addOutput(depthOutput)
            depthOutput.isFilteringEnabled = lidar.filtersDepth
            depthOutput.alwaysDiscardsLateDepthData = true
            orient(depthOutput.connection(with: .depthData), mirrored: false)
            let synchronizer = AVCaptureDataOutputSynchronizer(dataOutputs: [depthOutput, videoOutput])
            synchronizer.setDelegate(self, queue: depthQueue)
            depthSynchronizer = synchronizer
        } else {
            videoOutput.setSampleBufferDelegate(self, queue: queue)
        }
        input = cameraInput
        pressureObservation = device.observe(\.systemPressureState, options: [.new]) { [weak self] device, _ in
            self?.queue.async { self?.relievePressure(on: device) }
        }
    }

    private func orient(_ connection: AVCaptureConnection?, mirrored: Bool) {
        guard let connection = connection else { return }
        if #available(iOS 17.0, *) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
        } else if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }

    private func applyLens(_ lens: CameraLens) {
        if lens == .telephoto, let device = input?.device, device.isVirtualDevice,
           let index = device.constituentDevices.firstIndex(where: { $0.deviceType == .builtInTelephotoCamera }),
           index > 0, device.virtualDeviceSwitchOverVideoZoomFactors.indices.contains(index - 1) {
            let switchPoint = device.virtualDeviceSwitchOverVideoZoomFactors[index - 1].doubleValue
            applyZoom(CGFloat(switchPoint) / rawZoomAt1x)
        } else {
            applyZoom(lens.rawValue)
        }
    }

    /// Camera queue only.
    private func applyZoom(_ zoom: CGFloat) {
        guard let camera = currentZoomCamera() else { return }
        if setZoom(zoom, on: camera), reshape.isFollowingHips { resetTorsoTracking() }
    }

    private func currentZoomCamera() -> ZoomCamera? {
        guard let device = input?.device else { return nil }
        return ZoomCamera(device: device, rawAt1x: rawZoomAt1x, front: wantsFront,
                          lenses: CameraLens.allCases.filter { backCameras[$0] != nil })
    }

    /// Camera queue only. Lets the zoom queue zoom the current camera while it's ready or recording.
    private func updateZoomCamera() {
        let camera = mode != .lidar && (activity == .ready || activity == .recording) ? currentZoomCamera() : nil
        zoomLock.lock()
        zoomCamera = camera
        zoomLock.unlock()
    }

    /// Zoom queue.
    private func applyRequestedZoom() {
        zoomLock.lock()
        let value = requestedZoom
        requestedZoom = nil
        let camera = zoomCamera
        zoomLock.unlock()
        guard let value = value, let camera = camera else { return }
        if setZoom(value, on: camera) {
            queue.async { [self] in
                if reshape.isFollowingHips { resetTorsoTracking() }
            }
        }
    }

    /// Returns true after a big jump, when hip tracking should start over.
    @discardableResult
    private func setZoom(_ zoom: CGFloat, on camera: ZoomCamera) -> Bool {
        guard zoom.isFinite else { return false }
        let device = camera.device
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let rawZoom = zoom * camera.rawAt1x
            let minimum = max(1, device.minAvailableVideoZoomFactor)
            let maximum = max(minimum, min(device.maxAvailableVideoZoomFactor, 15 * camera.rawAt1x))
            let clamped = min(max(rawZoom, minimum), maximum)
            // The body matte keeps going through a zoom; starting it over on every step stalled the camera.
            let jumped = abs(clamped - device.videoZoomFactor) > device.videoZoomFactor * 0.14
            device.videoZoomFactor = clamped
            emit(.camera(CameraInfo(front: camera.front, lenses: camera.lenses,
                                    zoom: clamped / camera.rawAt1x,
                                    minZoom: minimum / camera.rawAt1x, maxZoom: maximum / camera.rawAt1x,
                                    supportsFarFocus: device.isLockingFocusWithCustomLensPositionSupported)))
            return jumped
        } catch {
            report(error)
            return false
        }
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
        let captureLook = look
        let captureReshape = reshape
        let captureRetouch = retouch
        let captureTurn = appliedTurn
        let hipReference = captureTurn.isSideways || captureReshape.isFollowingHips ? hipFollower.captureReference : nil
        let capture = PhotoCapture { [weak self] result in
            guard let self = self else { return }
            self.queue.async { self.photoCapture = nil }
            self.exportQueue.async {
                do {
                    let data = try result.get()
                    let sideways = captureTurn.isSideways
                    if !sideways, captureLook.isNeutral, captureReshape.strength == 0, !captureRetouch.isOn {
                        CaptureMedia.saveJPEG(data) { self.saved("Photo saved", error: $0) }
                        return
                    }
                    guard let decoded = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
                        throw CameraFailure.photoProcessing
                    }
                    // A sideways photo is saved upright and wide, like the preview.
                    let image = captureTurn.upright(decoded)
                    let photoReshape = sideways ? captureReshape.turnedSideways(for: image.extent.size) : captureReshape
                    let reshaped: CIImage?
                    if photoReshape.strength == 0 {
                        reshaped = nil
                    } else if photoReshape.isFollowingHips {
                        reshaped = HipFollower.reshapePhoto(image, settings: photoReshape, reference: hipReference)
                    } else {
                        reshaped = TorsoWarp.applyManual(to: image, settings: photoReshape)
                    }
                    let unapplied = photoReshape.strength > 0 && reshaped == nil
                    let message = unapplied ? "Photo saved without the waist edit" : "Photo saved"
                    if !sideways, reshaped == nil, captureLook.isNeutral, !captureRetouch.isOn {
                        CaptureMedia.saveJPEG(data) { self.saved(message, error: $0) }
                    } else {
                        let retouched = Retouch.applyToStill(captureRetouch, to: reshaped ?? image)
                        CaptureMedia.saveImage(captureLook.applyToStill(retouched), context: renderer) {
                            self.saved(message, error: $0)
                        }
                    }
                } catch { self.saved("Photo saved", error: error) }
            }
        }
        photoCapture = capture
        photoOutput.capturePhoto(with: settings, delegate: capture)
    }

    private func requestVideoStart() {
        Diagnostics.step("starting a \(mode.rawValue) recording")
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
        guard startTicket == ticket else { return }
        guard foreground, session.isRunning, !session.isInterrupted else {
            failVideo(CameraFailure.cameraUnavailable)
            return
        }
        guard authorized else { failVideo(CameraFailure.microphonePermission); return }
        do {
            try addMicrophone()
            guard let settings = audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) else {
                throw CameraFailure.microphoneUnavailable
            }
            audioSettings = settings
            queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self = self, self.startTicket == ticket else { return }
                self.failVideo(self.mode == .lidar ? CameraFailure.lidarNoFrames : CameraFailure.videoSetup)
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
        self.microphoneInput = microphoneInput
    }

    private func removeMicrophone() {
        guard let microphoneInput = microphoneInput else { return }
        self.microphoneInput = nil
        session.beginConfiguration()
        session.removeOutput(audioOutput)
        session.removeInput(microphoneInput)
        session.commitConfiguration()
    }

    private func stopVideo() {
        guard let recorder = recording else { return }
        let message = mode == .lidar ? "LiDAR video saved" : "Video saved"
        recording = nil
        audioSettings = nil
        loopClones()
        activity = .saving
        Diagnostics.step("stopping a \(mode.rawValue) recording")
        removeMicrophone()
        Diagnostics.step("saving a \(mode.rawValue) recording")
        recorder.finish { [weak self] result in
            switch result {
            case let .success(url):
                CaptureMedia.save(url, type: .video) { self?.saved(message, error: $0) }
            case let .failure(error): self?.saved(message, error: error)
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
        loopClones()
        removeMicrophone()
        restoreReady()
    }

    private func updateFarFocus() {
        guard let device = input?.device, device.isLockingFocusWithCustomLensPositionSupported else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if exposureSettings.farFocus {
                device.setFocusModeLocked(lensPosition: 1, completionHandler: nil)
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
        } catch { report(error) }
    }

    private func requestExposure() {
        exposureTurn = requestedTurn
        let run = ExposureRun(settings: exposureSettings, look: look)
        exposure = run
        activity = .preparingExposure
        CaptureMedia.authorize { [weak self, weak run] allowed in
            guard let self = self, let run = run else { return }
            self.queue.async {
                guard self.exposure === run else { return }
                if allowed { self.armExposure(run) }
                else { self.endExposure(save: false, error: CameraFailure.photoPermission) }
            }
        }
    }

    private func armExposure(_ run: ExposureRun) {
        guard foreground, session.isRunning, !session.isInterrupted, let device = input?.device,
              device.isExposureModeSupported(.custom) else {
            endExposure(save: false, error: CameraFailure.exposureUnavailable)
            return
        }
        let format = device.activeFormat
        let duration = format.maxExposureDuration
        guard duration.isNumeric, duration.seconds > 0 else {
            endExposure(save: false, error: CameraFailure.exposureUnavailable)
            return
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            run.camera = ExposureCameraState(device)
            if run.settings.farFocus, device.isLockingFocusWithCustomLensPositionSupported {
                device.setFocusModeLocked(lensPosition: 1, completionHandler: nil)
            } else if device.isFocusModeSupported(.locked) {
                device.focusMode = .locked
            }
            if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
            device.setExposureModeCustom(duration: duration, iso: format.maxISO) { [weak self, weak run] time in
                guard let self = self, let run = run else { return }
                self.queue.async {
                    guard self.exposure === run else { return }
                    if let deviceClock = self.videoOutput.connection(with: .video)?.inputPorts.first?.clock,
                       let captureClock = self.session.synchronizationClock {
                        run.adjustedTime = deviceClock.convertTime(time, to: captureClock)
                    } else {
                        run.adjustedTime = .invalid
                    }
                }
            }
        } catch {
            endExposure(save: false, error: error)
            return
        }

        queue.asyncAfter(deadline: .now() + max(6, duration.seconds * 3)) { [weak self, weak run] in
            guard let self = self, let run = run, self.exposure === run, run.deadline == nil else { return }
            self.endExposure(save: false, error: CameraFailure.exposureNoFrames)
        }
    }

    private func stackFrame(_ image: CIImage, run: ExposureRun) {
        if let deadline = run.deadline, DispatchTime.now() >= deadline {
            endExposure(save: true)
            return
        }
        do {
            guard let metalDevice = metalDevice else { throw CameraFailure.exposureProcessing }
            let accumulator = try run.accumulator ?? ExposureAccumulator(device: metalDevice, context: context,
                                                                          size: image.extent.size,
                                                                          style: run.settings.style)
            run.accumulator = accumulator
            let now = DispatchTime.now()
            try accumulator.append(image)
            if run.deadline == nil { startCountdown(run, at: now) }
            if now >= run.nextPreview {
                let snapshot = try accumulator.snapshot(fullResolution: false)
                let matte = personMatte(for: run.look, image: snapshot)
                let preview = run.look.apply(to: snapshot, personMatte: matte)
                frames.store(preview)
                pcLink.offer(preview)
                run.nextPreview = now + .milliseconds(200)
            }
        } catch { endExposure(save: false, error: error) }
    }

    private func startCountdown(_ run: ExposureRun, at start: DispatchTime) {
        let seconds = run.settings.seconds
        let deadline = start + .seconds(seconds)
        run.deadline = deadline
        activity = .exposing(seconds)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: start + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self, weak run] in
            guard let self = self, let run = run, self.exposure === run else { return }
            let now = DispatchTime.now()
            if now >= deadline {
                self.endExposure(save: true)
            } else {
                let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
                self.activity = .exposing(Int(ceil(remaining)))
            }
        }
        run.timer = timer
        timer.resume()
    }

    private func endExposure(save: Bool, error: Error? = nil) {
        guard let run = exposure else { return }
        exposure = nil
        liveMatte = nil
        run.timer?.cancel()
        do { try run.camera?.restore() }
        catch { report(error) }
        guard save, let accumulator = run.accumulator else {
            restoreReady()
            if let error = error { report(error) }
            else if save { report(CameraFailure.exposureNoFrames) }
            return
        }

        activity = .saving
        do {
            let snapshot = try accumulator.snapshot(fullResolution: true)
            let renderer = context
            exportQueue.async { [weak self, look = run.look, turn = exposureTurn] in
                let image = look.applyToStill(turn.upright(snapshot))
                CaptureMedia.saveImage(image, context: renderer) { self?.saved("Long exposure saved", error: $0) }
            }
        } catch { noticeAndReturn(error) }
    }

    private func handleSessionNotification(_ name: Notification.Name, reason: AVCaptureSession.InterruptionReason?) {
        if name == AVCaptureSession.interruptionEndedNotification {
            if foreground, activity == .unavailable { checkCameraPermission() }
            return
        }
        if activity == .recording { stopVideo() }
        if activity == .startingVideo { cancelVideoStart() }
        if activity.isExposing { endExposure(save: false) }
        stopClonePrompts()
        discardDrawnFrames()
        frames.store(nil)
        liveMatte = nil
        resetDepthReading()
        resetTorsoTracking()
        if activity == .ready { activity = .unavailable }
        if foreground {
            let message: String
            switch reason {
            case .videoDeviceNotAvailableDueToSystemPressure?:
                message = "Camera paused because the phone is too warm. Let it cool for a minute."
            case .videoDeviceInUseByAnotherClient?:
                message = "Another app is using the camera."
            default:
                message = name == AVCaptureSession.runtimeErrorNotification ? "Camera error. Restarting…" : "Camera interrupted"
            }
            Diagnostics.step("handling a camera interruption: \(message)")
            emit(.notice(message, isError: true))
        }
        if name == AVCaptureSession.runtimeErrorNotification {
            // A runtime error doesn't send an "interruption ended" notice, so try to restart on our own.
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self = self, self.foreground, self.activity == .unavailable else { return }
                self.checkCameraPermission()
            }
        }
    }

    // MARK: Clone

    private func runCloneCountdown(_ seconds: Int, status: @escaping (Int) -> CloneStatus,
                                   then finish: @escaping () -> Void) {
        cloneCountdown?.cancel()
        let total = max(1, seconds)
        let deadline = DispatchTime.now() + .seconds(total)
        cloneStatus = status(total)
        // Counts from the clock a few times a second, so a busy moment can't make it stall or skip.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let now = DispatchTime.now()
            if now < deadline {
                let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
                self.cloneStatus = status(max(1, Int(ceil(remaining))))
                return
            }
            self.cloneCountdown?.cancel()
            self.cloneCountdown = nil
            finish()
        }
        cloneCountdown = timer
        timer.resume()
    }

    private func captureClone(_ image: CIImage, matte: PersonMatteFrame?, at timestamp: CMTime) {
        guard timestamp.isNumeric else { return }
        let now = timestamp.seconds
        let start = cloneCaptureStart ?? now
        cloneCaptureStart = start
        do {
            // A frame where the person matte failed is skipped rather than saved without a cutout.
            if let matte = matte, let cutout = CloneKernels.cutout(image, matte: matte) {
                let writer = try cloneWriter ?? CloneWriter(size: Self.cloneSize(for: image.extent.size))
                cloneWriter = writer
                saveCloneFrame(Self.fitted(cutout, to: writer.size), shape: CloneWriter.shape(of: matte),
                               at: timestamp, to: writer)
            }
        } catch {
            stopClonePrompts()
            report(error)
            return
        }
        let length = Double(cloneSettings.length)
        let elapsed = now - start
        if elapsed >= length {
            finishCloneCapture()
        } else {
            cloneStatus = .capturing(Int(ceil(length - elapsed)))
        }
    }

    /// Draws and saves a clone frame on the clone queue. If it falls behind, frames are skipped there instead
    /// of slowing the camera.
    private func saveCloneFrame(_ frame: CIImage, shape: [UInt8]?, at timestamp: CMTime, to writer: CloneWriter) {
        cloneLock.lock()
        let busy = cloneFramesPending >= 3
        if !busy { cloneFramesPending += 1 }
        cloneLock.unlock()
        guard !busy else { return }
        let renderer = cloneContext
        let generation = cloneGeneration
        cloneQueue.async { [weak self] in
            var failure: Error?
            do { try writer.append(frame, shape: shape, at: timestamp, context: renderer) }
            catch { failure = error }
            guard let self = self else { return }
            self.cloneLock.lock()
            self.cloneFramesPending = max(0, self.cloneFramesPending - 1)
            self.cloneLock.unlock()
            guard let failure = failure else { return }
            self.queue.async {
                guard self.cloneGeneration == generation, self.cloneCapturing else { return }
                self.stopClonePrompts()
                self.report(failure)
            }
        }
    }

    /// Even sizes, 1080p at most, with the picture's shape.
    private static func cloneSize(for size: CGSize) -> CGSize {
        let fit = min(1, cloneLongSide / max(size.width, size.height, 1))
        return CGSize(width: max(2, (size.width * fit / 2).rounded() * 2), height: max(2, (size.height * fit / 2).rounded() * 2))
    }

    private func finishCloneCapture() {
        cloneCapturing = false
        cloneCaptureStart = nil
        guard let writer = cloneWriter else {
            loopClones()
            cloneStatus = idleCloneStatus
            report(CameraFailure.cloneFailed)
            return
        }
        cloneWriter = nil
        cloneStatus = .saving
        Diagnostics.step("saving a clone")
        let generation = cloneGeneration
        // After the frames still being saved on the clone queue.
        cloneQueue.async { writer.finish { [weak self] result in
            guard let self = self else { return }
            self.queue.async {
                guard self.cloneGeneration == generation else {
                    if case let .success(clip) = result { try? FileManager.default.removeItem(at: clip.url) }
                    return
                }
                switch result {
                case let .success(clip):
                    self.clonePlayers.append(ClonePlayer(clip: clip))
                    self.loopClones()
                    self.cloneStatus = self.idleCloneStatus
                    let count = self.clonePlayers.count
                    self.emit(.notice(count < CloneSettings.maxClones
                        ? "Clone \(count) placed. Add another or step into a free spot."
                        : "Clone \(count) placed. Step into a free spot.", isError: false))
                case let .failure(error):
                    self.loopClones()
                    self.cloneStatus = self.idleCloneStatus
                    self.report(error)
                }
            }
        } }
    }

    /// What NightCam Viewer shows over the picture, matching the phone's countdowns.
    private var linkStatus: PCLink.Status {
        switch cloneStatus {
        case let .countdown(seconds):
            return PCLink.Status(countdown: seconds, caption: "Get into place for your clone")
        case let .capturing(seconds):
            return PCLink.Status(countdown: seconds, caption: "Recording your clone", alert: true)
        case let .recordCountdown(seconds):
            return PCLink.Status(countdown: seconds, caption: "Recording starts")
        case .saving:
            return PCLink.Status(caption: "Placing your clone")
        case .none, .ready:
            break
        }
        if case let .exposing(seconds) = activity { return PCLink.Status(countdown: seconds, caption: "Long exposure") }
        return PCLink.Status(recording: activity == .recording)
    }

    private var idleCloneStatus: CloneStatus { clonePlayers.isEmpty ? .none : .ready(clonePlayers.count) }

    /// Every clone in one picture, newer clones in front of older ones.
    private func stackedClones(at time: Double, size: CGSize) -> CIImage? {
        let started = ProcessInfo.processInfo.systemUptime
        defer { PerfMeter.shared.time("clones", since: started) }
        var stack: CIImage?
        for player in clonePlayers {
            // Each clone is asked for a frame every time, so all of them keep the same time.
            guard let clip = player.frame(at: time), clip.extent.width > 0, clip.extent.height > 0,
                  size.width > 0, size.height > 0 else { continue }
            // Clones are kept at 1080p at most and scaled up for a 4K picture. One turned the other way is left out.
            let clipShape = clip.extent.width / clip.extent.height
            let pictureShape = size.width / size.height
            guard abs(clipShape - pictureShape) < pictureShape * 0.02 else { continue }
            let frame = Self.fitted(clip, to: size)
            stack = stack.map { frame.composited(over: $0) } ?? frame
        }
        return stack
    }

    private func loopClones() {
        clonePlayers.forEach { $0.restart(once: false) }
    }

    /// Cancels countdowns and an unfinished clone. Finished clones stay and start their loops again.
    private func stopClonePrompts() {
        dropCloneCapture()
        loopClones()
        cloneStatus = idleCloneStatus
    }

    private func dropCloneCapture() {
        cloneGeneration += 1
        cloneCountdown?.cancel()
        cloneCountdown = nil
        cloneCapturing = false
        cloneCaptureStart = nil
        if let writer = cloneWriter {
            // After the frames still being saved on the clone queue.
            cloneQueue.async { writer.cancel() }
        }
        cloneWriter = nil
    }

    private func clearClones() {
        dropCloneCapture()
        let clips = clonePlayers.map(\.clip)
        clonePlayers.removeAll()
        clips.forEach { try? FileManager.default.removeItem(at: $0.url) }
        cloneStatus = .none
    }

    private func checkLidarFrames(_ generation: Int) {
        guard generation == configureGeneration, mode == .lidar, foreground, activity == .ready else { return }
        guard !lidarFramesArrived else {
            lidarRestarted = false
            return
        }
        if lidarRestarted {
            lidarRestarted = false
            report(CameraFailure.lidarNoFrames)
        } else {
            lidarRestarted = true
            Diagnostics.step("restarting a depth camera that sent no frames")
            configureOrReport()
        }
    }

    /// Lowers the frame rate while the phone is hot, as Apple recommends, so the camera isn't shut off.
    private func relievePressure(on device: AVCaptureDevice) {
        guard device === input?.device, mode != .longExposure else { return }
        let level = device.systemPressureState.level
        // A hot phone is slowed a little (24 fps), and more only when it's about to shut the camera off.
        let slowed: Int32? = level == .critical ? 15 : level == .serious ? 24 : nil
        guard slowed != pressureFrameRate else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let current = pressureFrameRate, (slowed ?? Int32.max) > current, now - pressureSlowedAt < Self.pressureHold {
            // Speeds up only once it has stayed cooler for a while.
            guard !pressureRecheck else { return }
            pressureRecheck = true
            let generation = configureGeneration
            let wait = Self.pressureHold - (now - pressureSlowedAt) + 0.1
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self = self else { return }
                self.pressureRecheck = false
                guard self.configureGeneration == generation, let device = self.input?.device else { return }
                self.relievePressure(on: device)
            }
            return
        }
        if let rate = slowed, !device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameRate <= Double(rate) && $0.maxFrameRate >= Double(rate)
        }) { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if let rate = slowed {
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: rate)
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: rate)
            } else {
                setSteadyFrameRate(device)
            }
            pressureFrameRate = slowed
            if slowed != nil { pressureSlowedAt = now }
            let fourK = mode == .video && fullResolution
            if let rate = slowed {
                Diagnostics.step("slowing the camera to \(rate) fps because the phone is warm")
                let hd = fourK ? " The live view is in HD until it cools; recordings stay 4K." : ""
                emit(.notice("Phone is hot, so the camera slowed to \(rate) fps.\(hd)", isError: false))
            } else {
                Diagnostics.step("restoring the camera frame rate")
                emit(.notice(fourK ? "Phone cooled down. Back to 30 fps and 4K." : "Phone cooled down. Back to 30 fps.",
                             isError: false))
            }
        } catch { report(error) }
    }

    /// Video stays at 30 fps and gets grainier in dim light instead of slowing down. Back LiDAR asks for 30.
    /// Other modes let the camera choose. Call with the device locked.
    private func setSteadyFrameRate(_ device: AVCaptureDevice) {
        device.activeVideoMinFrameDuration = .invalid
        device.activeVideoMaxFrameDuration = .invalid
        guard device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameRate <= 30 && $0.maxFrameRate >= 30
        }) else { return }
        if mode == .video {
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
        } else if mode == .lidar, device.position == .back {
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        }
    }

    private func resetTorsoTracking() {
        hipFollower.reset()
        setFollowedWaist(nil)
        torsoTracking = mode.supportsReshape && reshape.isFollowingHips ? .searching : .off
    }

    private func setFollowedWaist(_ center: CGPoint?) {
        if let current = followedWaist, let center = center,
           hypot(current.x - center.x, current.y - center.y) < 0.004 { return }
        guard followedWaist != center else { return }
        followedWaist = center
        emit(.followedWaist(center))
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
        if case let .notice(message, isError) = event { pcLink.showNotice(message, isError: isError) }
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }
}
