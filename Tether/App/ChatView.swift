import AVKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct TetherApp: App {
    @StateObject private var chat = ChatModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ChatView(chat: chat)
                .preferredColorScheme(.dark)
        }
        .onChange(of: phase) { phase in
            switch phase {
            case .active: chat.wake()
            case .background: chat.sleep()
            default: break
            }
        }
    }
}

final class ChatModel: ObservableObject {
    @Published private(set) var messages = [ChatMessage]()
    @Published private(set) var connected = false
    @Published private(set) var sending = [String: Double]()
    @Published private(set) var receiving = [Transfer]()
    @Published private(set) var preparing = 0
    @Published var problem: String?

    private let engine = ChatEngine()
    private var awake = false

    init() {
        engine.publish = { [weak self] snapshot in
            DispatchQueue.main.async { self?.apply(snapshot) }
        }
        engine.refresh()
        wake()
    }

    func wake() {
        guard !awake else { return }
        awake = true
        engine.start()
    }

    func sleep() {
        guard awake else { return }
        awake = false
        engine.stop()
    }

    func send(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        engine.sendText(trimmed)
    }

    func send(_ items: [PhotosPickerItem]) {
        preparing += items.count
        Task {
            for item in items {
                do {
                    if let prepared = try await Media.prepare(item) { engine.sendFile(prepared) }
                } catch {
                    await MainActor.run { self.problem = "One photo or video couldn't be added." }
                }
                await MainActor.run { self.preparing -= 1 }
            }
        }
    }

    func send(files urls: [URL]) {
        preparing += urls.count
        Task {
            for url in urls {
                do {
                    engine.sendFile(try await Media.prepare(file: url))
                } catch {
                    await MainActor.run { self.problem = "One file couldn't be added." }
                }
                await MainActor.run { self.preparing -= 1 }
            }
        }
    }

    func deleteAll() {
        engine.deleteAll()
    }

    func saveToPhotos(_ message: ChatMessage) {
        Task {
            let saved = await Media.saveToPhotos(message)
            await MainActor.run {
                self.problem = saved ? "Saved to Photos" : "Couldn't save. Allow Tether to add photos in Settings."
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await MainActor.run {
                if self.problem?.hasPrefix("Saved") == true { self.problem = nil }
            }
        }
    }

    private func apply(_ snapshot: ChatSnapshot) {
        if messages != snapshot.messages { messages = snapshot.messages }
        if connected != snapshot.connected {
            connected = snapshot.connected
            // While the PC is connected the screen stays on, so a big video isn't cut off by the phone locking.
            UIApplication.shared.isIdleTimerDisabled = snapshot.connected
        }
        if sending != snapshot.sending { sending = snapshot.sending }
        if receiving != snapshot.receiving { receiving = snapshot.receiving }
    }
}

struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}

struct ChatView: View {
    @ObservedObject var chat: ChatModel
    @State private var draft = ""
    @State private var picked = [PhotosPickerItem]()
    @State private var importing = false
    @State private var confirmDelete = false
    @State private var viewing: ChatMessage?
    @State private var sharing: SharedFile?

    private var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Color(white: 0.13)).frame(height: 1)
            conversation
            statusLine
            inputBar
        }
        .background(Color.black.ignoresSafeArea())
        .onChange(of: picked) { items in
            guard !items.isEmpty else { return }
            picked = []
            chat.send(items)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case let .success(urls) = result { chat.send(files: urls) }
        }
        .confirmationDialog("Delete the whole chat?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete on both devices", role: .destructive) { chat.deleteAll() }
        } message: {
            Text("Every message, photo, video and file is erased from this phone and from the PC. This can't be undone.")
        }
        .fullScreenCover(item: $viewing) { message in
            MediaViewer(message: message, save: { chat.saveToPhotos($0) })
        }
        .sheet(item: $sharing) { file in
            ShareSheet(url: file.url)
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Tether")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                HStack(spacing: 6) {
                    Circle()
                        .fill(chat.connected ? Color.green : Color(white: 0.4))
                        .frame(width: 7, height: 7)
                    Text(chat.connected ? "PC connected" : "Not connected: plug into the PC and open Tether there")
                        .font(.caption)
                        .foregroundStyle(Color(white: 0.6))
                        .lineLimit(1)
                }
            }
            Spacer()
            Button {
                confirmDelete = true
            } label: {
                Image(systemName: "trash")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(chat.messages.isEmpty ? Color(white: 0.35) : .white)
                    .frame(width: 40, height: 40)
            }
            .disabled(chat.messages.isEmpty)
            .accessibilityLabel("Delete the chat")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    if chat.messages.isEmpty {
                        Text("Nothing here yet.\nMessages only travel over the USB cable, and stay on this phone and your PC until you delete them.")
                            .font(.footnote)
                            .foregroundStyle(Color(white: 0.5))
                            .multilineTextAlignment(.center)
                            .padding(.top, 80)
                            .padding(.horizontal, 32)
                    }
                    ForEach(Array(chat.messages.enumerated()), id: \.element.id) { index, message in
                        if index == 0 || !Calendar.current.isDate(message.date, inSameDayAs: chat.messages[index - 1].date) {
                            Text(message.date.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color(white: 0.45))
                                .padding(.top, 6)
                        }
                        MessageRow(message: message, progress: chat.sending[message.id],
                                   open: { viewing = $0 },
                                   save: { chat.saveToPhotos($0) },
                                   share: { message in
                                       if let url = Storage.shareURL(for: message) { sharing = SharedFile(url: url) }
                                   })
                            .id(message.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                if let last = chat.messages.last?.id { proxy.scrollTo(last, anchor: .bottom) }
            }
            .onChange(of: chat.messages.last?.id) { last in
                guard let last = last else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        let parts = statusParts
        if !parts.isEmpty {
            Text(parts.joined(separator: "   "))
                .font(.caption)
                .foregroundStyle(Color(white: 0.6))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                .onTapGesture { chat.problem = nil }
        }
    }

    private var statusParts: [String] {
        var parts = [String]()
        if chat.preparing > 0 { parts.append("Preparing \(chat.preparing)…") }
        for transfer in chat.receiving { parts.append("Receiving \(transfer.name) \(Int(transfer.fraction * 100))%") }
        if let problem = chat.problem { parts.append(problem) }
        return parts
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            PhotosPicker(selection: $picked, maxSelectionCount: 30, matching: .any(of: [.images, .videos])) {
                barIcon("photo.on.rectangle")
            }
            .accessibilityLabel("Send photos or videos")
            Button {
                importing = true
            } label: {
                barIcon("paperclip")
            }
            .accessibilityLabel("Send a file")
            TextField("Message", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            Button {
                chat.send(text: draft)
                draft = ""
            } label: {
                Image(systemName: "arrow.up")
                    .font(.body.weight(.bold))
                    .foregroundStyle(.black)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(canSend ? Color.white : Color(white: 0.3)))
            }
            .disabled(!canSend)
            .accessibilityLabel("Send")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.black)
    }

    private func barIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 19, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 36, height: 36)
    }
}

struct MessageRow: View {
    let message: ChatMessage
    let progress: Double?
    let open: (ChatMessage) -> Void
    let save: (ChatMessage) -> Void
    let share: (ChatMessage) -> Void

    var body: some View {
        HStack(spacing: 0) {
            if message.isMine { Spacer(minLength: 56) }
            VStack(alignment: message.isMine ? .trailing : .leading, spacing: 4) {
                bubble
                    .contextMenu {
                        if message.kind == .text {
                            Button {
                                UIPasteboard.general.string = message.text ?? ""
                            } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                            }
                        } else {
                            if message.kind == .image || message.kind == .video {
                                Button {
                                    save(message)
                                } label: {
                                    Label("Save to Photos", systemImage: "square.and.arrow.down")
                                }
                            }
                            Button {
                                share(message)
                            } label: {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                HStack(spacing: 10) {
                    if let progress = progress { Text("Sending \(Int(progress * 100))%") }
                    Text(message.date.formatted(date: .omitted, time: .shortened))
                    if message.kind == .image || message.kind == .video {
                        Button {
                            save(message)
                        } label: {
                            Label("Save to Photos", systemImage: "square.and.arrow.down")
                                .foregroundStyle(Color(white: 0.75))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .font(.caption2)
                .foregroundStyle(Color(white: 0.45))
            }
            if !message.isMine { Spacer(minLength: 56) }
        }
    }

    @ViewBuilder private var bubble: some View {
        switch message.kind {
        case .text:
            Text(message.text ?? "")
                .font(.body)
                .foregroundStyle(.white)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(message.isMine ? Color(white: 0.2) : Color(white: 0.09),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color(white: message.isMine ? 0.2 : 0.16), lineWidth: 1))
        case .image, .video:
            Thumbnail(message: message)
                .onTapGesture { open(message) }
        case .file:
            Button {
                share(message)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "doc.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message.name ?? "File")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(ByteCountFormatter.string(fromByteCount: message.size ?? 0, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(Color(white: 0.55))
                    }
                    Image(systemName: "square.and.arrow.up")
                        .foregroundStyle(Color(white: 0.7))
                }
                .padding(12)
                .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color(white: 0.16), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
    }
}

struct Thumbnail: View {
    let message: ChatMessage
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Rectangle()
                    .fill(Color(white: 0.1))
                    .frame(width: 220, height: 160)
            }
            if message.kind == .video {
                Image(systemName: "play.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
                    .padding(16)
                    .background(Color.black.opacity(0.55), in: Circle())
            }
        }
        .frame(maxWidth: 260, maxHeight: 340)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .task(id: message.id) { image = await Media.thumbnail(message) }
    }
}

struct MediaViewer: View {
    let message: ChatMessage
    let save: (ChatMessage) -> Void
    @State private var saved = false
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var sharing: SharedFile?
    @State private var zoom: CGFloat = 1

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            Group {
                if message.kind == .video {
                    VideoPlayer(player: player)
                        .ignoresSafeArea(edges: .bottom)
                } else if let image = image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(zoom)
                        .gesture(MagnificationGesture()
                            .onChanged { zoom = max(1, $0) }
                            .onEnded { _ in withAnimation(.easeOut(duration: 0.2)) { zoom = 1 } })
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Button("Done") { dismiss() }
                    .font(.body.weight(.semibold))
                Spacer()
                Button {
                    save(message)
                    saved = true
                } label: {
                    Label(saved ? "Saved" : "Save to Photos", systemImage: saved ? "checkmark" : "square.and.arrow.down")
                        .font(.body.weight(.semibold))
                }
                .disabled(saved)
                Button {
                    if let url = Storage.shareURL(for: message) { sharing = SharedFile(url: url) }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("Share")
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(Color.black.opacity(0.5))
        }
        .preferredColorScheme(.dark)
        .onAppear {
            guard let url = message.fileURL else { return }
            if message.kind == .video {
                let player = AVPlayer(url: url)
                self.player = player
                player.play()
            }
        }
        .task {
            guard message.kind == .image, let url = message.fileURL else { return }
            image = await Task.detached(priority: .userInitiated) { UIImage(contentsOfFile: url.path) }.value
        }
        .onDisappear { player?.pause() }
        .sheet(item: $sharing) { file in
            ShareSheet(url: file.url)
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
