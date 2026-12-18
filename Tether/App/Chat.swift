import Foundation

/// One message. The same fields go over the cable as JSON, so the PC and the phone read each other's.
struct ChatMessage: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case text, image, video, file
    }

    let id: String
    let at: Double
    let from: String
    let kind: Kind
    var text: String?
    var name: String?
    var size: Int64?

    var isMine: Bool { from == ChatEngine.me }

    var date: Date { Date(timeIntervalSince1970: at) }

    /// Where the photo, video or file is kept on this phone.
    var fileURL: URL? {
        kind == .text ? nil : Storage.files.appendingPathComponent(Storage.fileName(id: id, name: name))
    }
}

struct Transfer: Identifiable, Equatable {
    let id: String
    let name: String
    let fraction: Double
}

struct ChatSnapshot {
    var messages: [ChatMessage]
    var connected: Bool
    var sending: [String: Double]
    var receiving: [Transfer]
}

/// Everything Tether keeps is in one folder inside the app, left out of iCloud and computer backups.
/// Deleting the chat empties it.
enum Storage {
    static let root: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Tether", isDirectory: true)
    }()
    static let files = root.appendingPathComponent("files", isDirectory: true)
    /// Files still arriving.
    static let parts = root.appendingPathComponent("parts", isDirectory: true)
    /// Photos and videos being prepared, and copies made for the share sheet.
    static let scratch = root.appendingPathComponent("scratch", isDirectory: true)
    static let index = root.appendingPathComponent("chat.json")

    static func prepare() {
        let manager = FileManager.default
        for folder in [root, files, parts, scratch] {
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = root
        try? folder.setResourceValues(values)
    }

    static func empty(_ folder: URL) {
        let manager = FileManager.default
        for item in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            try? manager.removeItem(at: item)
        }
    }

    static func fileName(id: String, name: String?) -> String {
        let ext = String(((name ?? "") as NSString).pathExtension.lowercased()
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
        return ext.isEmpty || ext.count > 8 ? id : "\(id).\(ext)"
    }

    static func scratchURL(_ ext: String) -> URL {
        scratch.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext.isEmpty ? "bin" : ext.lowercased())
    }

    /// The file under its own name, for the share sheet. A hard link, so nothing is copied.
    static func shareURL(for message: ChatMessage) -> URL? {
        guard let source = message.fileURL else { return nil }
        let folder = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let name = (message.name ?? source.lastPathComponent)
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let target = folder.appendingPathComponent(name.isEmpty ? source.lastPathComponent : name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                try FileManager.default.linkItem(at: source, to: target)
            } catch {
                try FileManager.default.copyItem(at: source, to: target)
            }
            return target
        } catch {
            return nil
        }
    }
}

/// Keeps the chat and syncs it with the PC over the cable.
///
/// When they connect, each side lists what it has. Each then sends what the other is missing, so messages
/// written while unplugged go across as soon as the cable is back. Deleting the chat records the moment
/// it was deleted; the other side erases everything up to then as soon as it hears about it.
final class ChatEngine {
    static let me = "phone"

    var publish: ((ChatSnapshot) -> Void)?

    private let queue = DispatchQueue(label: "com.tether.chat", qos: .userInitiated)
    private let link = Link()
    private var messages = [ChatMessage]()
    private var wipedAt = 0.0
    private var connected = false
    private var incoming = [String: Incoming]()
    private var sending = [String: Double]()
    private var publishScheduled = false

    private final class Incoming {
        let message: ChatMessage
        let part: URL
        let handle: FileHandle
        var received: Int64 = 0

        init(message: ChatMessage, part: URL, handle: FileHandle) {
            self.message = message
            self.part = part
            self.handle = handle
        }
    }

    private struct Index: Codable {
        var wipedAt: Double
        var messages: [ChatMessage]
    }

    private struct Sync: Codable {
        var ids: [String]
        var wipedAt: Double
    }

    private struct Wipe: Codable {
        var at: Double
    }

    private enum Frame: UInt8 {
        case hello = 0, sync = 1, message = 2, chunk = 3, wipe = 4
    }

    init() {
        link.onConnected = { [weak self] in self?.queue.async { self?.didConnect() } }
        link.onDisconnected = { [weak self] in self?.queue.async { self?.didDisconnect() } }
        link.onFrame = { [weak self] type, payload in self?.queue.sync { self?.receive(type, payload) } }
        link.onFileProgress = { [weak self] id, sent, size in
            self?.queue.async { self?.progressed(id, sent: sent, size: size) }
        }
        queue.async { [weak self] in self?.load() }
    }

    func start() { link.start() }

    func stop() { link.stop() }

    func refresh() {
        queue.async { [weak self] in self?.publishNow() }
    }

    func sendText(_ text: String) {
        queue.async { [self] in
            let message = ChatMessage(id: UUID().uuidString, at: nextTime(), from: Self.me, kind: .text, text: text)
            insert(message)
            save()
            publishNow()
            transmit(message)
        }
    }

    func sendFile(_ prepared: Media.Prepared) {
        queue.async { [self] in
            let id = UUID().uuidString
            let destination = Storage.files.appendingPathComponent(Storage.fileName(id: id, name: prepared.name))
            do {
                try FileManager.default.moveItem(at: prepared.url, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: prepared.url)
                return
            }
            let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            let message = ChatMessage(id: id, at: nextTime(), from: Self.me, kind: prepared.kind,
                                      name: prepared.name, size: size)
            insert(message)
            save()
            publishNow()
            transmit(message)
        }
    }

    /// Erases the whole chat here, and on the PC now or as soon as it's connected again.
    func deleteAll() {
        queue.async { [self] in
            let at = nextTime()
            wipe(through: at)
            for entry in incoming.values { drop(entry) }
            sending.removeAll()
            link.cancelFiles()
            Storage.empty(Storage.files)
            Storage.empty(Storage.parts)
            Storage.empty(Storage.scratch)
            save()
            publishNow()
            if connected, let json = try? JSONEncoder().encode(Wipe(at: at)) {
                link.send(Frame.wipe.rawValue, json)
            }
        }
    }

    // MARK: - On the queue

    private func load() {
        Storage.prepare()
        Storage.empty(Storage.parts)
        Storage.empty(Storage.scratch)
        if let data = try? Data(contentsOf: Storage.index), let index = try? JSONDecoder().decode(Index.self, from: data) {
            wipedAt = index.wipedAt
            messages = index.messages.filter { message in
                guard let url = message.fileURL else { return true }
                return FileManager.default.fileExists(atPath: url.path)
            }
        }
        publishNow()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(Index(wipedAt: wipedAt, messages: messages)) else { return }
        try? data.write(to: Storage.index, options: .atomic)
    }

    private func nextTime() -> Double {
        max(Date().timeIntervalSince1970, (messages.last?.at ?? 0) + 0.001, wipedAt + 0.001)
    }

    private func insert(_ message: ChatMessage) {
        let outOfOrder = (messages.last?.at ?? 0) > message.at
        messages.append(message)
        if outOfOrder { messages.sort { $0.at < $1.at } }
    }

    private func transmit(_ message: ChatMessage) {
        guard connected, let json = try? JSONEncoder().encode(message) else { return }
        link.send(Frame.message.rawValue, json)
        if message.kind != .text, let url = message.fileURL, let size = message.size, size > 0 {
            sending[message.id] = 0
            link.sendFile(id: message.id, url: url, size: size)
        }
    }

    private func didConnect() {
        connected = true
        let hello = (try? JSONSerialization.data(withJSONObject: ["app": "Tether", "protocol": 1])) ?? Data()
        link.send(Frame.hello.rawValue, hello)
        if let json = try? JSONEncoder().encode(Sync(ids: messages.map(\.id), wipedAt: wipedAt)) {
            link.send(Frame.sync.rawValue, json)
        }
        publishNow()
    }

    private func didDisconnect() {
        connected = false
        for entry in incoming.values { drop(entry) }
        sending.removeAll()
        publishNow()
    }

    private func receive(_ type: UInt8, _ payload: Data) {
        switch Frame(rawValue: type) {
        case .sync?:
            guard let sync = try? JSONDecoder().decode(Sync.self, from: payload) else { return }
            if sync.wipedAt > wipedAt { wipe(through: sync.wipedAt) }
            let theirs = Set(sync.ids)
            for message in messages where !theirs.contains(message.id) { transmit(message) }
        case .message?:
            guard let message = try? JSONDecoder().decode(ChatMessage.self, from: payload), message.id.utf8.count == 36,
                  message.at > wipedAt, incoming[message.id] == nil,
                  !messages.contains(where: { $0.id == message.id }) else { return }
            if message.kind == .text {
                insert(message)
                save()
                publishNow()
                return
            }
            let part = Storage.parts.appendingPathComponent(message.id)
            guard FileManager.default.createFile(atPath: part.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: part) else { return }
            let entry = Incoming(message: message, part: part, handle: handle)
            incoming[message.id] = entry
            if (message.size ?? 0) <= 0 { finish(entry) } else { publishNow() }
        case .chunk?:
            guard payload.count > 36 else { return }
            let id = String(decoding: payload.prefix(36), as: UTF8.self)
            guard let entry = incoming[id] else { return }
            let bytes = payload.dropFirst(36)
            do {
                try entry.handle.write(contentsOf: bytes)
            } catch {
                drop(entry)
                publishNow()
                return
            }
            entry.received += Int64(bytes.count)
            if entry.received >= (entry.message.size ?? 0) { finish(entry) } else { schedulePublish() }
        case .wipe?:
            guard let order = try? JSONDecoder().decode(Wipe.self, from: payload) else { return }
            wipe(through: order.at)
        default:
            break
        }
    }

    private func finish(_ entry: Incoming) {
        try? entry.handle.close()
        incoming[entry.message.id] = nil
        guard let destination = entry.message.fileURL else { return }
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: entry.part, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: entry.part)
            publishNow()
            return
        }
        insert(entry.message)
        save()
        publishNow()
    }

    private func drop(_ entry: Incoming) {
        try? entry.handle.close()
        try? FileManager.default.removeItem(at: entry.part)
        incoming[entry.message.id] = nil
    }

    /// Erases every message up to `at`, with its file.
    private func wipe(through at: Double) {
        wipedAt = max(wipedAt, at)
        let gone = messages.filter { $0.at <= wipedAt }
        guard !gone.isEmpty || !incoming.isEmpty else {
            save()
            return
        }
        messages.removeAll { $0.at <= wipedAt }
        for message in gone {
            if let url = message.fileURL { try? FileManager.default.removeItem(at: url) }
            sending[message.id] = nil
        }
        for entry in incoming.values where entry.message.at <= wipedAt { drop(entry) }
        if !gone.isEmpty { link.cancelFiles() }
        save()
        publishNow()
        DispatchQueue.main.async { Media.cache.removeAllObjects() }
    }

    private func progressed(_ id: String, sent: Int64, size: Int64) {
        if sent >= size {
            sending[id] = nil
            publishNow()
        } else if sending[id] != nil {
            sending[id] = Double(sent) / Double(max(size, 1))
            schedulePublish()
        }
    }

    private func publishNow() {
        let receiving = incoming.values
            .map { Transfer(id: $0.message.id, name: $0.message.name ?? "File",
                            fraction: Double($0.received) / Double(max($0.message.size ?? 1, 1))) }
            .sorted { $0.id < $1.id }
        publish?(ChatSnapshot(messages: messages, connected: connected, sending: sending, receiving: receiving))
    }

    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.publishScheduled = false
            self?.publishNow()
        }
    }
}
