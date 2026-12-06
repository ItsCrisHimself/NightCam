import CoreImage
import Darwin
import Foundation
import ImageIO
import Metal

/// Sends the live picture, as the preview shows it, to NightCam Viewer on a computer over the USB cable.
///
/// It listens only on the phone's own loopback address. A computer reaches that through the cable, using
/// Apple's USB service (the one iTunes, Apple Devices and Sideloadly use); Wi-Fi and the internet can't
/// connect to it. Nothing is encoded unless a viewer is connected.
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
        case hello = 0, frame = 1, status = 2
    }

    private static let maxLongSide: CGFloat = 1920
    private static let frameInterval = 1.0 / 30
    private static let quality = 0.72

    private let queue = DispatchQueue(label: "com.nightcam.pclink", qos: .userInitiated)
    private let context: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // Only touched on `queue`.
    private var listener: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var client: Int32 = -1
    private var status = Status()

    // Read from the camera queue, so guarded by the lock.
    private let lock = NSLock()
    private var connected = false
    private var encoding = false
    private var lastFrame = 0.0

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

    /// Called with every preview frame. Frames are skipped while the last one is still on its way, so a
    /// slow cable never holds up the camera.
    func offer(_ image: CIImage) {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        guard connected, !encoding, now - lastFrame >= Self.frameInterval * 0.9 else {
            lock.unlock()
            return
        }
        encoding = true
        lastFrame = now
        lock.unlock()
        queue.async { [self] in
            if client >= 0, let jpeg = encode(image) { send(.frame, jpeg) }
            lock.lock()
            encoding = false
            lock.unlock()
        }
    }

    func setStatus(_ status: Status) {
        queue.async { [self] in
            guard status != self.status else { return }
            self.status = status
            sendStatus()
        }
    }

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
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let hello = try? JSONSerialization.data(withJSONObject: ["app": "NightCam", "version": version, "protocol": 1])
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
        lock.unlock()
        guard client >= 0 else { return }
        close(client)
        client = -1
        Diagnostics.step("USB viewer disconnected")
    }

    private func sendStatus() {
        guard client >= 0, let data = try? JSONEncoder().encode(status) else { return }
        send(.status, data)
    }

    private func encode(_ image: CIImage) -> Data? {
        let extent = image.extent
        guard !extent.isInfinite, extent.width >= 2, extent.height >= 2 else { return nil }
        var picture = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let scale = min(1, Self.maxLongSide / max(extent.width, extent.height))
        if scale < 1 {
            picture = picture.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let size = CGRect(x: 0, y: 0, width: floor(extent.width * scale), height: floor(extent.height * scale))
        let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: Self.quality]
        return context.jpegRepresentation(of: picture.cropped(to: size), colorSpace: colorSpace, options: options)
    }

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
