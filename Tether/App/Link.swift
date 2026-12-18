import Darwin
import Foundation

/// The cable connection to Tether on the PC.
///
/// It listens only on the phone's own loopback address. The PC reaches that through the USB cable, using
/// Apple's USB service (the one iTunes, Apple Devices and Sideloadly use); Wi-Fi and the internet can't
/// connect to it, and the app never connects anywhere itself.
///
/// Every message is one byte for its type, four for its length (big-endian), then the payload.
final class Link {
    static let port: UInt16 = 52_811
    static let chunkSize = 256 * 1024
    private static let maxFrame = 16 * 1024 * 1024

    private enum Job {
        case frame(UInt8, Data)
        case file(id: String, url: URL, offset: Int64, size: Int64)
    }

    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?
    /// Called on the reading thread; the next message isn't read until it returns.
    var onFrame: ((UInt8, Data) -> Void)?
    /// A file's id, the bytes sent so far, and its size.
    var onFileProgress: ((String, Int64, Int64) -> Void)?

    private let lock = NSCondition()
    private var running = false
    private var run = 0
    private var client: Int32 = -1
    private var connection = 0
    private var jobs = [Job]()

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        running = true
        run += 1
        let current = run
        let thread = Thread { [weak self] in self?.serve(current) }
        thread.name = "Tether link"
        thread.start()
    }

    /// Closes everything, for when the app leaves the screen.
    func stop() {
        lock.lock()
        running = false
        run += 1
        let socket = client
        lock.unlock()
        if socket >= 0 { shutdown(socket, SHUT_RDWR) }
    }

    func send(_ type: UInt8, _ payload: Data) {
        add(.frame(type, payload))
    }

    /// Sends a file in chunks. Other messages go out between its chunks, so a big video doesn't hold up text.
    func sendFile(id: String, url: URL, size: Int64) {
        add(.file(id: id, url: url, offset: 0, size: size))
    }

    func cancelFiles() {
        lock.lock()
        jobs.removeAll { job in
            if case .file = job { return true }
            return false
        }
        lock.unlock()
    }

    private func add(_ job: Job) {
        lock.lock()
        if client >= 0 {
            jobs.append(job)
            lock.broadcast()
        }
        lock.unlock()
    }

    private func isCurrent(_ current: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running && run == current
    }

    private func serve(_ current: Int) {
        while isCurrent(current) {
            let listener = Self.openListener()
            guard listener >= 0 else {
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            while isCurrent(current) {
                var wait = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                let ready = poll(&wait, 1, 500)
                if ready < 0, errno != EINTR { break }
                guard ready > 0 else { continue }
                let socket = accept(listener, nil, nil)
                guard socket >= 0 else {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                    break
                }
                talk(socket, current)
            }
            close(listener)
        }
    }

    private func talk(_ socket: Int32, _ current: Int) {
        // An accepted socket inherits the listener's non-blocking mode; this one blocks.
        _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) & ~O_NONBLOCK)
        var one: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        lock.lock()
        guard running, run == current else {
            lock.unlock()
            close(socket)
            return
        }
        client = socket
        connection += 1
        let id = connection
        jobs.removeAll()
        lock.unlock()

        let senderDone = DispatchSemaphore(value: 0)
        let sender = Thread { [weak self] in
            self?.sendLoop(socket, id)
            senderDone.signal()
        }
        sender.name = "Tether sender"
        sender.start()
        onConnected?()

        var header = [UInt8](repeating: 0, count: 5)
        while true {
            let gotHeader = header.withUnsafeMutableBytes { Self.readAll(socket, $0.baseAddress!, 5) }
            guard gotHeader else { break }
            let size = Int(header[1]) << 24 | Int(header[2]) << 16 | Int(header[3]) << 8 | Int(header[4])
            guard size <= Self.maxFrame else { break }
            var payload = Data(count: size)
            if size > 0 {
                let gotPayload = payload.withUnsafeMutableBytes { Self.readAll(socket, $0.baseAddress!, size) }
                guard gotPayload else { break }
            }
            onFrame?(header[0], payload)
        }

        lock.lock()
        client = -1
        connection += 1
        jobs.removeAll()
        lock.broadcast()
        lock.unlock()
        shutdown(socket, SHUT_RDWR)
        senderDone.wait()
        close(socket)
        onDisconnected?()
    }

    private func sendLoop(_ socket: Int32, _ id: Int) {
        while true {
            lock.lock()
            while jobs.isEmpty, connection == id { lock.wait() }
            guard connection == id else {
                lock.unlock()
                return
            }
            let job = jobs.removeFirst()
            lock.unlock()
            switch job {
            case let .frame(type, payload):
                guard Self.writeFrame(socket, type, payload) else {
                    shutdown(socket, SHUT_RDWR)
                    return
                }
            case let .file(fileID, url, offset, size):
                guard let chunk = Self.chunk(of: url, at: offset), !chunk.isEmpty else { continue }
                var payload = Data(fileID.utf8)
                payload.append(chunk)
                guard Self.writeFrame(socket, 3, payload) else {
                    shutdown(socket, SHUT_RDWR)
                    return
                }
                let sent = offset + Int64(chunk.count)
                onFileProgress?(fileID, sent, size)
                if sent < size {
                    lock.lock()
                    if connection == id { jobs.append(.file(id: fileID, url: url, offset: sent, size: size)) }
                    lock.unlock()
                }
            }
        }
    }

    private static func chunk(of url: URL, at offset: Int64) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: chunkSize)
        } catch {
            return nil
        }
    }

    private static func readAll(_ socket: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Bool {
        var done = 0
        while done < count {
            let read = recv(socket, buffer + done, count - done, 0)
            if read > 0 {
                done += read
            } else if read < 0, errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private static func writeFrame(_ socket: Int32, _ type: UInt8, _ payload: Data) -> Bool {
        let size = UInt32(payload.count)
        var frame = Data([type, UInt8(size >> 24), UInt8((size >> 16) & 0xFF), UInt8((size >> 8) & 0xFF), UInt8(size & 0xFF)])
        frame.append(payload)
        return frame.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var done = 0
            while done < raw.count {
                let written = Darwin.send(socket, base + done, raw.count - done, 0)
                if written > 0 {
                    done += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private static func openListener() -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 2) == 0 else {
            close(fd)
            return -1
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        return fd
    }
}
