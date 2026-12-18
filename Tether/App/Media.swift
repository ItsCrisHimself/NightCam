import AVFoundation
import ImageIO
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// A video from the photo picker, copied into Tether's own folder.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = Storage.scratchURL(received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

/// Turns photos and videos into kinds both devices can show: JPEG photos and H.264 MP4 videos, without the
/// location they were taken at.
enum Media {
    struct Prepared {
        let url: URL
        let kind: ChatMessage.Kind
        let name: String
    }

    enum Problem: Error {
        case unreadable
    }

    static let cache = NSCache<NSString, UIImage>()

    static func prepare(_ item: PhotosPickerItem) async throws -> Prepared? {
        if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
            guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { return nil }
            return try await video(movie.url, name: "Video.mp4")
        }
        guard let data = try await item.loadTransferable(type: Data.self) else { return nil }
        return try image(data, name: "Photo.jpg")
    }

    /// A file picked in the Files app.
    static func prepare(file url: URL) async throws -> Prepared {
        let access = url.startAccessingSecurityScopedResource()
        let ext = url.pathExtension.lowercased()
        let name = url.lastPathComponent
        let copy = Storage.scratchURL(ext)
        do {
            try FileManager.default.copyItem(at: url, to: copy)
        } catch {
            if access { url.stopAccessingSecurityScopedResource() }
            throw error
        }
        if access { url.stopAccessingSecurityScopedResource() }
        let base = (name as NSString).deletingPathExtension
        let type = UTType(filenameExtension: ext)
        if let type = type, type.conforms(to: .movie) {
            if ["mp4", "m4v"].contains(ext) { return Prepared(url: copy, kind: .video, name: name) }
            return try await video(copy, name: base + ".mp4")
        }
        if let type = type, type.conforms(to: .image) {
            if ["jpg", "jpeg", "png", "gif", "webp"].contains(ext) { return Prepared(url: copy, kind: .image, name: name) }
            let data = try Data(contentsOf: copy)
            try? FileManager.default.removeItem(at: copy)
            return try image(data, name: base + ".jpg")
        }
        return Prepared(url: copy, kind: .file, name: name)
    }

    private static func image(_ data: Data, name: String) throws -> Prepared {
        guard let picture = UIImage(data: data), let jpeg = picture.jpegData(compressionQuality: 0.92) else {
            throw Problem.unreadable
        }
        let url = Storage.scratchURL("jpg")
        try jpeg.write(to: url)
        return Prepared(url: url, kind: .image, name: name)
    }

    private static func video(_ source: URL, name: String) async throws -> Prepared {
        defer { try? FileManager.default.removeItem(at: source) }
        let asset = AVURLAsset(url: source)
        // H.264 at up to 4K, which the PC plays without extra codecs. Smaller videos keep their size.
        let presets = AVAssetExportSession.exportPresets(compatibleWith: asset)
        let preset = presets.contains(AVAssetExportPreset3840x2160) ? AVAssetExportPreset3840x2160 : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { throw Problem.unreadable }
        let output = Storage.scratchURL("mp4")
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        session.metadataItemFilter = .forSharing()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { done.resume() }
        }
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: output)
            throw session.error ?? Problem.unreadable
        }
        return Prepared(url: output, kind: .video, name: name)
    }

    /// Saves a photo or video into the phone's photo library. Only adding is asked for, never reading.
    static func saveToPhotos(_ message: ChatMessage) async -> Bool {
        guard message.kind == .image || message.kind == .video, let url = message.fileURL else { return false }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                if message.kind == .video {
                    _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                } else {
                    _ = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// A small picture for the chat, kept in memory only.
    static func thumbnail(_ message: ChatMessage) async -> UIImage? {
        if let cached = cache.object(forKey: message.id as NSString) { return cached }
        guard let url = message.fileURL else { return nil }
        let kind = message.kind
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            switch kind {
            case .image:
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 900
                ]
                guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
                return UIImage(cgImage: thumb)
            case .video:
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 900, height: 900)
                guard let frame = try? generator.copyCGImage(at: CMTime(seconds: 0.1, preferredTimescale: 600),
                                                             actualTime: nil) else { return nil }
                return UIImage(cgImage: frame)
            case .text, .file:
                return nil
            }
        }.value
        if let image = image { cache.setObject(image, forKey: message.id as NSString) }
        return image
    }
}
