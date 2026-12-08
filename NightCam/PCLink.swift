import CoreImage
import CoreMedia
import Darwin
import Foundation
import Metal
import VideoToolbox

/// Sends the live picture, as the preview shows it, to NightCam Viewer on a computer over the USB cable.
///
/// It listens only on the phone's own loopback address. A computer reaches that through the cable, using
/// Apple's USB service (the one iTunes, Apple Devices and Sideloadly use); Wi-Fi and the internet can't
/// connect to it. Nothing is encoded unless a viewer is connected.
///
/// The picture goes as H.264 from the phone's hardware encoder at the camera's full size, up to 4K, so 4K
/// stays smooth even on a USB 2 cable.
final class PCLink {
    static let port: UInt16 = 52_810

    struct Status: Codable, Equatable {
        var recording = false
        var countdown: Int?
        var caption: String?
        /// Shown in red, like the clone recording countdown on the phone.
        var alert = false
    }

    private enum Message: UInt8 {
        case hello = 0, status = 2, video = 3, notice = 4, stats = 5
    }

    private static let frameInterval = 1.0 / 30
    /// A frame older than this when it's ready to go is dropped, and a keyframe sent soon after instead,
    /// so a viewer that fell behind catches up at once rather than freezing.
    private static let staleAfter = 0.25
    /// Frames being drawn or encoded at once. Two lets one encode while the next is prepared.
    private static let maxInFlight = 2
    private static let startCode: [UInt8] = [0, 0, 0, 1]

    private let queue = DispatchQueue(label: "com.nightcam.pclink", qos: .userInitiated)
    private let context: CIContext
    /// Drawn like the recording, so the computer shows the same colors as the saved video.
    private let colorSpace = CaptureMedia.colorSpace

    private enum Frame {
        case image(CIImage)
        /// Already drawn by the camera, shared with the preview and the recording.
        case pixels(CVPixelBuffer)
    }

    // Only touched on `queue`.
    private var listener: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var client: Int32 = -1
    /// Reads what the viewer sends back: a request for a keyframe, or the end of the connection.
    private var clientSource: DispatchSourceRead?
    private var status = Status()
    private var session: VTCompressionSession?
    private var sessionSize = CGSize.zero
    private var sessionTurned = false
    private var sessionGeneration = 0
    private var needsKeyFrame = true
    /// Frames the encoder failed in a row. A few means it's stuck, so it's started over.
    private var failedFrames = 0
    /// After a late frame was dropped, the frames built on it are dropped too until the next keyframe,
    /// so the viewer never shows a smeared picture.
    private var droppingUntilKey = false

    // Read from the camera queue, so guarded by the lock.
    private let lock = NSLock()
    private var connected = false
    private var inFlight = 0
    private var lastFrame = 0.0
    /// Set when the encoder stopped answering, so the next frame starts a fresh one.
    private var stalled = false
    /// While a frame is being written to a slow viewer. That's the cable, not the encoder, so the
    /// encoder isn't restarted for it.
    private var sending = false

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        } else {
            context = CIContext(options: [.cacheIntermediates: false])
        }
    }

    /// Opens the cable connection point. Safe to call again.
    func start() {
        queue.async { [self] in
            guard listener < 0 else { return }
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = Self.port.bigEndian
            address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, listen(fd, 4) == 0 else {
                close(fd)
                Diagnostics.step("couldn't open the USB viewer link (\(errno))")
                return
            }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            listener = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptViewer() }
            source.setCancelHandler { close(fd) }
            acceptSource = source
            source.resume()
        }
    }

    /// Closes everything, for when the app leaves the screen.
    func stop() {
        queue.async { [self] in
            acceptSource?.cancel()
            acceptSource = nil
            listener = -1
            dropViewer()
        }
    }

    /// Whether NightCam Viewer is connected, so the camera knows to share each drawn frame.
    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connected
    }

    /// Called with every preview frame. Frames are skipped while two are still being encoded, so the stream
    /// never holds up the camera.
    func offer(_ image: CIImage) {
        submit(.image(image))
    }

    /// A frame the camera already drew. A wide one goes to the encoder as it is.
    func offer(_ pixels: CVPixelBuffer) {
        submit(.pixels(pixels))
    }

    private func submit(_ frame: Frame) {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        // If the encoder ever stops answering, start a fresh one rather than freeze the stream.
        if inFlight >= Self.maxInFlight, now - lastFrame > 1.0, !sending {
            inFlight = 0
            stalled = true
            PerfMeter.shared.count("stream.encoderStalled")
        }
        if connected, inFlight >= Self.maxInFlight { PerfMeter.shared.count("stream.busy") }
        guard connected, inFlight < Self.maxInFlight, now - lastFrame >= Self.frameInterval * 0.9 else {
            lock.unlock()
            return
        }
        inFlight += 1
        lastFrame = now
        lock.unlock()
        queue.async { [self] in
            // When a frame goes to the encoder, its output handler counts it as done.
            guard client >= 0, encode(frame, at: now) else {
                finishedFrame()
                return
            }
        }
    }

    private func finishedFrame() {
        lock.lock()
        inFlight = max(0, inFlight - 1)
        lock.unlock()
    }

    /// The last second's lag measurements, for the viewer's log on the PC.
    func sendStats(_ stats: [String: Any]) {
        queue.async { [self] in
            guard client >= 0, JSONSerialization.isValidJSONObject(stats),
                  let data = try? JSONSerialization.data(withJSONObject: stats) else { return }
            send(.stats, data)
        }
    }

    /// Shows a message on the viewer for a few seconds, like the phone's own notices.
    func showNotice(_ text: String, isError: Bool) {
        queue.async { [self] in
            guard client >= 0,
                  let data = try? JSONSerialization.data(withJSONObject: ["text": text, "error": isError]) else { return }
            send(.notice, data)
        }
    }

    func setStatus(_ status: Status) {
        queue.async { [self] in
            guard status != self.status else { return }
            self.status = status
            sendStatus()
        }
    }

    // MARK: Connection

    private func acceptViewer() {
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return }
        // The newest viewer takes over, so reopening the viewer always works.
        dropViewer()
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        client = fd
        needsKeyFrame = true
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readViewer(fd) }
        source.setCancelHandler { close(fd) }
        clientSource = source
        source.resume()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let hello = try? JSONSerialization.data(withJSONObject: ["app": "NightCam", "version": version, "protocol": 2])
        send(.hello, hello ?? Data())
        sendStatus()
        guard client >= 0 else { return }
        lock.lock()
        connected = true
        lock.unlock()
        Diagnostics.step("USB viewer connected")
    }

    private func dropViewer() {
        lock.lock()
        connected = false
        inFlight = 0
        lock.unlock()
        endSession()
        guard client >= 0 else { return }
        if let source = clientSource {
            // Its cancel handler closes the connection.
            source.cancel()
            clientSource = nil
        } else {
            close(client)
        }
        client = -1
        Diagnostics.step("USB viewer disconnected")
    }

    /// NightCam Viewer 2.1 and later sends a 1 when it lost its place and needs a keyframe to go on.
    private func readViewer(_ fd: Int32) {
        guard fd == client else { return }
        var bytes = [UInt8](repeating: 0, count: 64)
        let count = read(fd, &bytes, bytes.count)
        if count == 0 || count < 0 && errno != EINTR && errno != EAGAIN {
            dropViewer()
            return
        }
        if count > 0, bytes[0..<count].contains(1) {
            needsKeyFrame = true
            PerfMeter.shared.count("stream.keyRequests")
        }
    }

    private func sendStatus() {
        guard client >= 0, let data = try? JSONEncoder().encode(status) else { return }
        send(.status, data)
    }

    // MARK: Encoding

    /// The camera's own size, kept within 4K so every H.264 decoder can play it.
    private static func streamSize(for size: CGSize) -> CGSize {
        let scale = min(1, 3840 / max(size.width, size.height), 2160 / min(size.width, size.height))
        let width = max(16, Int(size.width * scale) & ~1)
        let height = max(16, Int(size.height * scale) & ~1)
        return CGSize(width: width, height: height)
    }

    private func encode(_ frame: Frame, at time: Double) -> Bool {
        lock.lock()
        let restart = stalled
        stalled = false
        lock.unlock()
        if restart {
            Diagnostics.step("restarting the USB viewer encoder after it stopped answering")
            PerfMeter.shared.count("stream.restart")
            endSession()
        }
        // Waited too long behind a slow viewer: skipped, and the next frame is a keyframe.
        if ProcessInfo.processInfo.systemUptime - time > Self.staleAfter {
            needsKeyFrame = true
            PerfMeter.shared.count("stream.staleBeforeEncode")
            return false
        }
        let image: CIImage
        switch frame {
        case .image(let picture): image = picture
        case .pixels(let pixels): image = CIImage(cvPixelBuffer: pixels, options: [.colorSpace: colorSpace])
        }
        let extent = image.extent
        guard !extent.isInfinite, extent.width >= 16, extent.height >= 16 else { return false }
        // An upright frame goes turned a quarter clockwise: hardware encoders and decoders take 4K wide but
        // not 4K tall. The viewer turns it back.
        let turned = extent.height > extent.width
        var source = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        var sourceSize = extent.size
        if turned {
            source = source.transformed(by: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: extent.width))
            sourceSize = CGSize(width: extent.height, height: extent.width)
        }
        let size = Self.streamSize(for: sourceSize)
        if session == nil || size != sessionSize || turned != sessionTurned {
            guard startSession(size) else { return false }
            sessionTurned = turned
        }
        guard let session = session else { return false }
        let buffer: CVPixelBuffer
        if case .pixels(let pixels) = frame, !turned, size == sourceSize,
           CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA {
            // Already the right size and way round: no drawing at all.
            buffer = pixels
        } else {
            guard let pool = VTCompressionSessionGetPixelBufferPool(session) else { return false }
            var created: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created) == kCVReturnSuccess, let drawn = created else {
                return false
            }
            let placed = source
                .transformed(by: CGAffineTransform(scaleX: size.width / sourceSize.width, y: size.height / sourceSize.height))
            context.render(placed, to: drawn, bounds: CGRect(origin: .zero, size: size), colorSpace: colorSpace)
            buffer = drawn
        }

        let options: CFDictionary? = needsKeyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let generation = sessionGeneration
        let result = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 1_000_000),
            duration: .invalid, frameProperties: options, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard let self = self else { return }
            self.queue.async { self.encoded(status, sample, generation: generation, turned: turned, time: time) }
        }
        guard result == noErr else { return false }
        needsKeyFrame = false
        return true
    }

    private func encoded(_ status: OSStatus, _ sample: CMSampleBuffer?, generation: Int, turned: Bool, time: Double) {
        // A frame from a session that was replaced was already counted as done.
        guard generation == sessionGeneration else { return }
        // The encoder is done with it. Sending is apart, so a slow cable never looks like a stuck encoder.
        finishedFrame()
        PerfMeter.shared.time("stream.encode", since: time)
        guard status == noErr, let sample = sample, client >= 0 else {
            if status != noErr { PerfMeter.shared.count("stream.failed") }
            needsKeyFrame = true
            if status != noErr {
                failedFrames += 1
                // An encoder that keeps failing (for one, after the hardware encoder was busy with a clone)
                // is replaced, instead of stuttering until the camera restarts.
                if failedFrames >= 3 {
                    failedFrames = 0
                    Diagnostics.step("restarting the USB viewer encoder after it failed \(status)")
                    endSession()
                }
            }
            return
        }
        failedFrames = 0
        guard let payload = Self.annexB(sample, turned: turned) else { return }
        let key = (payload.first ?? 0) & 1 != 0
        if key {
            droppingUntilKey = false
            PerfMeter.shared.count("stream.keys")
        } else if droppingUntilKey || ProcessInfo.processInfo.systemUptime - time > Self.staleAfter {
            // Behind a slow viewer: dropped instead of sent late, and a keyframe lets it pick up again.
            droppingUntilKey = true
            needsKeyFrame = true
            PerfMeter.shared.count("stream.dropped")
            return
        }
        lock.lock()
        sending = true
        lock.unlock()
        let sendStarted = ProcessInfo.processInfo.systemUptime
        send(.video, payload)
        PerfMeter.shared.time("stream.send", since: sendStarted)
        PerfMeter.shared.count("stream.sent")
        PerfMeter.shared.count("stream.bytes", payload.count)
        lock.lock()
        sending = false
        lock.unlock()
    }

    /// The frame as the viewer wants it: flags (1 keyframe, 2 turned), a timestamp in microseconds, then the
    /// picture as Annex B H.264 with the stream settings in front of every keyframe.
    private static func annexB(_ sample: CMSampleBuffer, turned: Bool) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sample),
              let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)

        var payload = Data([(key ? 1 : 0) | (turned ? 2 : 0)])
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        var micros = UInt64(max(0, time.isNumeric ? time.seconds * 1_000_000 : 0)).bigEndian
        payload.append(Data(bytes: &micros, count: 8))

        var lengthSize: Int32 = 4
        if key {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: &lengthSize)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer = pointer else { return nil }
                payload.append(contentsOf: startCode)
                payload.append(pointer, count: size)
            }
        } else {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: nil,
                                                               nalUnitHeaderLengthOut: &lengthSize)
        }

        let total = CMBlockBufferGetDataLength(block)
        var avcc = Data(count: total)
        let copied = avcc.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: base)
        }
        guard copied == noErr, (1...4).contains(lengthSize) else { return nil }
        let prefix = Int(lengthSize)
        var offset = 0
        while offset + prefix <= total {
            var length = 0
            for byte in avcc[offset..<offset + prefix] { length = length << 8 | Int(byte) }
            offset += prefix
            guard length > 0, offset + length <= total else { break }
            payload.append(contentsOf: startCode)
            payload.append(avcc[offset..<offset + length])
            offset += length
        }
        return payload
    }

    private func startSession(_ size: CGSize) -> Bool {
        endSession()
        let source: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Int(size.width),
            kCVPixelBufferHeightKey: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        // Low-latency rate control sends each frame as soon as it's encoded.
        var created: VTCompressionSession?
        for specification in [[kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary, nil] {
            let result = VTCompressionSessionCreate(
                allocator: nil, width: Int32(size.width), height: Int32(size.height), codecType: kCMVideoCodecType_H264,
                encoderSpecification: specification, imageBufferAttributes: source as CFDictionary,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
            if result == noErr, created != nil { break }
            created = nil
        }
        guard let session = created else {
            Diagnostics.step("couldn't start the USB viewer encoder at \(Int(size.width))x\(Int(size.height))")
            return false
        }
        // About 50 Mbit/s at 4K and 12 Mbit/s at 1080p, a small part of even a USB 2 cable.
        let bitRate = Int(size.width * size.height * 30 * 0.2)
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: kCFBooleanTrue as Any,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: kCFBooleanFalse as Any,
            kVTCompressionPropertyKey_ExpectedFrameRate: 30,
            // A keyframe every second at most, so a viewer that missed a frame never waits long.
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 30,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 1,
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        ]
        for (key, value) in properties {
            VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
        sessionSize = size
        sessionGeneration += 1
        needsKeyFrame = true
        return true
    }

    private func endSession() {
        guard let session = session else { return }
        VTCompressionSessionInvalidate(session)
        self.session = nil
        sessionSize = .zero
        sessionGeneration += 1
        needsKeyFrame = true
        droppingUntilKey = false
        lock.lock()
        inFlight = 0
        lock.unlock()
    }

    // MARK: Sending

    /// Each message is a type byte, a big-endian length, then the payload.
    private func send(_ type: Message, _ payload: Data) {
        guard client >= 0 else { return }
        var header = Data([type.rawValue])
        var length = UInt32(payload.count).bigEndian
        header.append(Data(bytes: &length, count: 4))
        guard write(header), write(payload) else {
            dropViewer()
            return
        }
    }

    private func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(client, base + offset, raw.count - offset, 0)
                if sent < 0, errno == EINTR { continue }
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
    }
}
