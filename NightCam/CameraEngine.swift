import AVFoundation
import CoreImage
import Metal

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
        didSet { if activity != oldValue { emit(.activity(activity)) } }
    }
    private var foreground = true
    private var waitingForCameraPermission = false
    private var wantsFront = false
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
    private var pressureThrottled = false
    private var configureGeneration = 0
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
    private lazy var torsoTracker = TorsoTracker(captureQueue: queue)
    private lazy var hipFollower = HipFollower(captureQueue: queue)
    private var followedWaist: CGPoint?
    private var absSettings = AbsSettings()
    private var followedAbs: CGPoint?
    private var torsoTracking = TorsoTrackingStatus.off {
        didSet { if torsoTracking != oldValue { emit(.torsoTracking(torsoTracking)) } }
    }
    private var exposureSettings = LongExposureSettings()
    private var exposure: ExposureRun?
    private var requestedTurn = DeviceTurn.portrait
    private var appliedTurn = DeviceTurn.portrait
    private var uprightPool: (pool: CVPixelBufferPool, size: CGSize)?
    private var cloneSettings = CloneSettings()
    private var cloneCountdown: DispatchSourceTimer?
    private var cloneCapturing = false
    private var cloneCaptureStart: Double?
    private var cloneWriter: CloneWriter?
    private var clonePlayer: ClonePlayer?
    private var cloneGeneration = 0
    private var cloneStatus = CloneStatus.none {
        didSet { if cloneStatus != oldValue { emit(.clone(cloneStatus)) } }
    }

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
                checkCameraPermission()
            } else {
                if activity == .recording { stopVideo() }
                if activity == .startingVideo { cancelVideoStart() }
                if activity.isExposing { endExposure(save: false) }
                stopClonePrompts()
                if session.isRunning { session.stopRunning() }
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

    func selectLens(_ lens: CameraLens) {
        queue.async { [self] in
            guard activity == .ready, mode != .lidar, !wantsFront, backCameras[lens] != nil else { return }
            let previous = backLens
            backLens = lens
            // A different lens moves the picture, so a placed clone would no longer line up.
            if previous != lens { clearClone() }
            if input?.device.isVirtualDevice == true || previous == lens {
                resetTorsoTracking()
                applyLens(lens)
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
            guard mode != .lidar, activity == .ready || activity == .recording else { return }
            applyZoom(value)
        }
    }

    func setLook(_ look: CameraLook) {
        queue.async { [self] in
            self.look = look
            if !look.needsPersonMatte, !(mode == .lidar && lidar.display.isBodyEffect) { liveMatte = nil }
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
            let wasTracking = reshape.isTracking
            let wasFollowing = reshape.isFollowingHips
            let changedMode = reshape.mode != settings.mode
            reshape = settings
            if changedMode || wasTracking != settings.isTracking || wasFollowing != settings.isFollowingHips
                || settings.strength == 0 && torsoTracking == .unavailable {
                resetTorsoTracking()
            }
        }
    }

    func setAbs(_ settings: AbsSettings) {
        queue.async { [self] in
            let wasFollowing = absSettings.isFollowingHips
            absSettings = settings
            guard wasFollowing != settings.isFollowingHips else { return }
            setFollowedAbs(nil)
            if !reshape.isFollowingHips { hipFollower.reset() }
        }
    }

    func setTurn(_ turn: DeviceTurn) {
        queue.async { [self] in requestedTurn = turn }
    }

    func setClone(_ settings: CloneSettings) {
        queue.async { [self] in cloneSettings = settings }
    }

    /// Counts down, then records you for the clone's length. Starting again replaces the old clone.
    func startClone() {
        queue.async { [self] in
            guard mode == .video, activity == .ready, foreground, session.isRunning,
                  cloneCountdown == nil, !cloneCapturing else { return }
            guard CloneKernels.isAvailable else { report(CameraFailure.cloneFailed); return }
            clearClone()
            Diagnostics.step("counting down to record a clone")
            runCloneCountdown(cloneSettings.delay, status: CloneStatus.countdown) { [weak self] in
                guard let self = self else { return }
                guard self.mode == .video, self.activity == .ready, self.foreground, self.session.isRunning else {
                    self.cloneStatus = .none
                    return
                }
                Diagnostics.step("recording a clone")
                self.cloneCapturing = true
                self.cloneCaptureStart = nil
                self.cloneStatus = .capturing(self.cloneSettings.length)
            }
        }
    }

    func removeClone() {
        queue.async { [self] in clearClone() }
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
            case .video where clonePlayer != nil:
                // With a clone placed, recording counts down first so you can walk into place.
                runCloneCountdown(cloneSettings.delay, status: CloneStatus.recordCountdown) { [weak self] in
                    guard let self = self else { return }
                    self.cloneStatus = self.clonePlayer == nil ? .none : .ready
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
        var pixels = cameraPixels
        if turn.isSideways {
            if let upright = turnedUpright(cameraImage, turn: turn) {
                source = upright.image
                pixels = upright.pixels
            } else {
                turn = .portrait
            }
        }
        // Sideways, the waist and abs follow your hips and keep the size they had on your body.
        let body = turn.isSideways ? sidewaysReshape(for: source.extent.size) : reshape
        let sixPack = turn.isSideways ? sidewaysAbs(for: source.extent.size) : absSettings
        // One hip follower serves both the waist target and the abs.
        let followsWaist = mode.supportsReshape && body.isFollowingHips
        let followsAbs = mode.supportsReshape && sixPack.isFollowingHips
        var hips: HipFollower.Update?
        if followsWaist || followsAbs {
            let preferred = followsWaist
                ? CGPoint(x: body.manual.center.x, y: body.manual.center.y + 0.035)
                : CGPoint(x: sixPack.center.x, y: sixPack.center.y + 0.16)
            hips = hipFollower.update(pixels, aspect: Double(source.extent.height / source.extent.width),
                                      preferred: preferred)
        }
        let reshapedImage: CIImage
        if mode.supportsReshape, body.strength > 0 {
            switch body.mode {
            case .manual:
                reshapedImage = reshapeManually(source, hips: hips, settings: body)
            case .tracking:
                let (result, status) = torsoTracker.process(pixels, image: source, settings: body)
                torsoTracking = status
                reshapedImage = result
            }
        } else {
            reshapedImage = source
        }
        let shaped = shapeAbs(reshapedImage, hips: hips, settings: sixPack)
        let cloning = mode == .video && (cloneCapturing || clonePlayer != nil)
        let matte = personMatte(for: look, image: reshapedImage, pixels: reshapedImage === source ? pixels : nil,
                                required: cloning)
        // The clone is stored with its body edits but before the filter, so the filter is applied once to
        // both of you together.
        if cloneCapturing { captureClone(shaped, matte: matte, at: timestamp) }
        var scene = shaped
        var filterMatte = look.needsPersonMatte ? matte : nil
        if mode == .video, let player = clonePlayer {
            // A recording starts the clone from its beginning and plays it once.
            if activity == .startingVideo, recording == nil, audioSettings != nil { player.restart(once: true) }
            if timestamp.isNumeric, let clone = player.frame(at: timestamp.seconds),
               clone.extent.size == shaped.extent.size,
               let placed = CloneKernels.composite(shaped, clone: clone, liveMatte: matte) {
                scene = placed
                if let matte = matte, look.needsPersonMatte { filterMatte = CloneKernels.bothPeople(matte, clone: clone) }
            }
        }
        publishFrame(look.apply(to: scene, personMatte: filterMatte, grainPhase: grainPhase(at: timestamp)),
                     timestamp: timestamp, turn: turn)
    }

    private func shapeAbs(_ image: CIImage, hips: HipFollower.Update?, settings: AbsSettings) -> CIImage {
        guard mode.supportsReshape, settings.strength > 0 else { return image }
        guard settings.followHips else { return AbsShading.apply(to: image, settings: settings) ?? image }
        let center = hips?.anchor?.target(offset: settings.followOffset)
        setFollowedAbs(center)
        guard let center = center, let hips = hips else { return image }
        return AbsShading.apply(to: image, settings: settings, following: center, visibility: hips.visibility) ?? image
    }

    private func reshapeManually(_ image: CIImage, hips: HipFollower.Update?, settings: TorsoReshapeSettings) -> CIImage {
        guard settings.isFollowingHips else {
            let result = TorsoWarp.applyManual(to: image, settings: settings)
            torsoTracking = result == nil ? .unavailable : .off
            return result ?? image
        }
        guard TorsoWarp.isManualAvailable, let hips = hips else {
            torsoTracking = .unavailable
            return image
        }
        let center = hips.anchor?.target(offset: settings.manual.followOffset)
        setFollowedWaist(center)
        torsoTracking = hips.status
        guard let center = center else { return image }
        return TorsoWarp.applyManual(to: image, settings: settings, following: center, visibility: hips.visibility) ?? image
    }

    /// Only Video turns sideways: photos come from the photo output, which stays portrait. The turn holds
    /// while recording or capturing a clone, so every frame of a file has the same size.
    private func frameTurn() -> DeviceTurn {
        guard mode == .video else { return .portrait }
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

    // Frame fractions stretch when the frame turns wide, so sizes are converted to keep the same size on
    // your body. Positions come from your hips.
    private func sidewaysReshape(for size: CGSize) -> TorsoReshapeSettings {
        var body = reshape
        guard body.mode == .manual, size.width > 0 else { return body }
        let ratio = size.height / size.width
        body.manual.followHips = true
        body.manual.width *= Double(ratio)
        body.manual.height /= Double(ratio)
        body.manual.followOffset = CGPoint(x: body.manual.followOffset.x * ratio, y: body.manual.followOffset.y / ratio)
        return body
    }

    private func sidewaysAbs(for size: CGSize) -> AbsSettings {
        var sixPack = absSettings
        guard size.width > 0 else { return sixPack }
        let ratio = size.height / size.width
        sixPack.followHips = true
        sixPack.width *= Double(ratio)
        sixPack.height /= Double(ratio)
        sixPack.followOffset = CGPoint(x: sixPack.followOffset.x * ratio, y: sixPack.followOffset.y / ratio)
        return sixPack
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
            publishFrame(front ? mirrored(rendered) : rendered, timestamp: timestamp)
            return
        }
        guard let depth = depth else {
            if now - lastDepthFrame > 0.6 { depthReading = .waiting }
            if now - lastDepthFrame > 1 {
                updateFrameSize(cameraImage.extent.size)
                publishFrame(front ? mirrored(cameraImage) : cameraImage, timestamp: timestamp)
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
        publishFrame(front ? mirrored(rendered.image) : rendered.image, timestamp: timestamp)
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
        return matte.mask(for: image, pixels: pixels)
    }

    private func grainPhase(at timestamp: CMTime) -> Double {
        timestamp.isNumeric ? floor(timestamp.seconds.truncatingRemainder(dividingBy: 60) * 120) : 0
    }

    /// `image` is upright and is what gets recorded; the screen shows it turned back to portrait.
    private func publishFrame(_ image: CIImage, timestamp: CMTime, turn: DeviceTurn = .portrait) {
        frames.store(turn.onScreen(image))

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
        clearClone()
        if session.isRunning { session.stopRunning() }
        input = nil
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
        pressureThrottled = false
        input = nil
        microphoneInput = nil
        let cameraInput = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(cameraInput) else { throw CameraFailure.cameraUnavailable }
        session.addInput(cameraInput)

        let preferredPreset: AVCaptureSession.Preset
        switch mode {
        case .photo: preferredPreset = .photo
        case .video: preferredPreset = .hd1920x1080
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

    private func applyZoom(_ zoom: CGFloat) {
        guard zoom.isFinite, let device = input?.device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let rawZoom = zoom * rawZoomAt1x
            let minimum = max(1, device.minAvailableVideoZoomFactor)
            let maximum = max(minimum, min(device.maxAvailableVideoZoomFactor, 15 * rawZoomAt1x))
            let clamped = min(max(rawZoom, minimum), maximum)
            if abs(clamped - device.videoZoomFactor) > device.videoZoomFactor * 0.14 {
                if reshape.isTracking || reshape.isFollowingHips { resetTorsoTracking() }
                liveMatte = nil
            }
            device.videoZoomFactor = clamped
            emit(.camera(CameraInfo(front: wantsFront, lenses: CameraLens.allCases.filter { backCameras[$0] != nil },
                                    zoom: device.videoZoomFactor / rawZoomAt1x,
                                    supportsFarFocus: device.isLockingFocusWithCustomLensPositionSupported)))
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
        let captureLook = look
        let captureReshape = reshape
        let captureAbs = mode.supportsReshape ? absSettings : AbsSettings()
        let reference = captureReshape.isTracking ? torsoTracker.captureReference : nil
        let hipReference = captureReshape.isFollowingHips || captureAbs.isFollowingHips ? hipFollower.captureReference : nil
        let capture = PhotoCapture { [weak self] result in
            guard let self = self else { return }
            self.queue.async { self.photoCapture = nil }
            self.exportQueue.async {
                do {
                    let data = try result.get()
                    if captureLook.isNeutral, captureReshape.strength == 0, captureAbs.strength == 0 {
                        CaptureMedia.saveJPEG(data) { self.saved("Photo saved", error: $0) }
                        return
                    }
                    guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
                        throw CameraFailure.photoProcessing
                    }
                    let reshaped: CIImage?
                    switch captureReshape.mode {
                    case .manual:
                        reshaped = captureReshape.isFollowingHips
                            ? HipFollower.reshapePhoto(image, settings: captureReshape, reference: hipReference)
                            : TorsoWarp.applyManual(to: image, settings: captureReshape)
                    case .tracking:
                        reshaped = TorsoTracker.reshapePhoto(image, settings: captureReshape, reference: reference)
                    }
                    let shaped = AbsShading.applyPhoto(reshaped ?? image, settings: captureAbs, reference: hipReference)
                    let unapplied = captureReshape.strength > 0 && reshaped == nil || captureAbs.strength > 0 && shaped == nil
                    let message = unapplied ? "Photo saved without body edits" : "Photo saved"
                    if reshaped == nil, shaped == nil, captureLook.isNeutral {
                        CaptureMedia.saveJPEG(data) { self.saved(message, error: $0) }
                    } else {
                        CaptureMedia.saveImage(captureLook.applyToStill(shaped ?? reshaped ?? image), context: renderer) {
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
        clonePlayer?.restart(once: false)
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
        clonePlayer?.restart(once: false)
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
                frames.store(run.look.apply(to: snapshot, personMatte: matte))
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
            exportQueue.async { [weak self, look = run.look] in
                let image = look.applyToStill(snapshot)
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
        var remaining = max(1, seconds)
        cloneStatus = status(remaining)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            remaining -= 1
            if remaining > 0 {
                self.cloneStatus = status(remaining)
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
                let writer = try cloneWriter ?? CloneWriter(size: image.extent.size)
                cloneWriter = writer
                try writer.append(cutout, shape: CloneWriter.shape(of: matte), at: timestamp, context: context)
            }
        } catch {
            clearClone()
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

    private func finishCloneCapture() {
        cloneCapturing = false
        cloneCaptureStart = nil
        guard let writer = cloneWriter else {
            cloneStatus = .none
            report(CameraFailure.cloneFailed)
            return
        }
        cloneWriter = nil
        cloneStatus = .saving
        Diagnostics.step("saving a clone")
        let generation = cloneGeneration
        writer.finish { [weak self] result in
            guard let self = self else { return }
            self.queue.async {
                guard self.cloneGeneration == generation else {
                    if case let .success(clip) = result { try? FileManager.default.removeItem(at: clip.url) }
                    return
                }
                switch result {
                case let .success(clip):
                    self.clonePlayer = ClonePlayer(clip: clip)
                    self.cloneStatus = .ready
                    self.emit(.notice("Clone placed. Step to the other side.", isError: false))
                case let .failure(error):
                    self.cloneStatus = .none
                    self.report(error)
                }
            }
        }
    }

    /// Cancels countdowns and an unfinished clone. A finished clone stays and starts its loop again.
    private func stopClonePrompts() {
        cloneCountdown?.cancel()
        cloneCountdown = nil
        if clonePlayer == nil || cloneCapturing {
            if cloneStatus != .none { clearClone() }
        } else {
            clonePlayer?.restart(once: false)
            cloneStatus = .ready
        }
    }

    private func clearClone() {
        cloneGeneration += 1
        cloneCountdown?.cancel()
        cloneCountdown = nil
        cloneCapturing = false
        cloneCaptureStart = nil
        cloneWriter?.cancel()
        cloneWriter = nil
        let clip = clonePlayer?.clip
        clonePlayer = nil
        if let clip = clip { try? FileManager.default.removeItem(at: clip.url) }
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
        let strained = level == .serious || level == .critical
        guard strained != pressureThrottled else { return }
        if strained, !device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameRate <= 15 && $0.maxFrameRate >= 20
        }) { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if strained {
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 20)
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 15)
            } else {
                device.activeVideoMinFrameDuration = .invalid
                device.activeVideoMaxFrameDuration = .invalid
                if mode == .lidar, device.position == .back, device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
                    $0.minFrameRate <= 30 && $0.maxFrameRate >= 30
                }) {
                    device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                }
            }
            pressureThrottled = strained
            Diagnostics.step(strained ? "slowing the camera because the phone is warm" : "restoring the camera frame rate")
        } catch { report(error) }
    }

    private func resetTorsoTracking() {
        torsoTracker.reset()
        hipFollower.reset()
        setFollowedWaist(nil)
        setFollowedAbs(nil)
        torsoTracking = mode.supportsReshape && (reshape.isTracking || reshape.isFollowingHips) ? .searching : .off
    }

    private func setFollowedAbs(_ center: CGPoint?) {
        if let current = followedAbs, let center = center,
           hypot(current.x - center.x, current.y - center.y) < 0.0018 { return }
        guard followedAbs != center else { return }
        followedAbs = center
        emit(.followedAbs(center))
    }

    private func setFollowedWaist(_ center: CGPoint?) {
        if let current = followedWaist, let center = center,
           hypot(current.x - center.x, current.y - center.y) < 0.0018 { return }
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
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }
}
