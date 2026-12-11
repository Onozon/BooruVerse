import Foundation
import SwiftUI
import UniformTypeIdentifiers

#if canImport(Photos)
import Photos
#endif

nonisolated enum PostImageSaverError: LocalizedError {
    case missingImage
    case missingOriginal
    case photosDenied
    case photosFailed

    var errorDescription: String? {
        switch self {
        case .missingImage: "Could not download the image."
        case .missingOriginal: "Original file URL is missing for this post."
        case .photosDenied: "Photo library access was denied."
        case .photosFailed: "Could not save to Photos."
        }
    }
}

nonisolated enum PostImageSaver {
    /// Original file URL only (plan: always original quality — no sample/viewer fallback).
    private static func downloadOriginal(for post: BooruPost) async throws -> URL {
        guard let url = post.fileURL else {
            throw PostImageSaverError.missingOriginal
        }
        return try await RemoteMediaFiles.download(from: url, fallbackExtension: normalizedExtension(post.normalizedFileExt))
    }

    static func imageData(for post: BooruPost) async throws -> Data {
        let file = try await downloadOriginal(for: post)
        defer { RemoteMediaFiles.removeFile(file) }
        return try await Task.detached(priority: .utility) {
            try Data(contentsOf: file, options: .mappedIfSafe)
        }.value
    }

    static func saveToPhotos(post: BooruPost) async throws {
        try await saveOriginalToPhotos(post: post)
    }

    static func saveOriginalToPhotos(post: BooruPost) async throws {
        try await ensurePhotosAccess()
        let file = try await downloadOriginal(for: post)
        defer { RemoteMediaFiles.removeFile(file) }
        try await saveFileToPhotos(file, isVideo: post.isVideo)
    }

    static func saveOriginal(_ post: BooruPost, to destination: URL) async throws {
        let file = try await downloadOriginal(for: post)
        defer { RemoteMediaFiles.removeFile(file) }
        try await Task.detached(priority: .utility) {
            let manager = FileManager.default
            let directory = destination.deletingLastPathComponent()
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let staged = directory.appendingPathComponent(".booruverse-\(UUID().uuidString)")
            defer { try? manager.removeItem(at: staged) }
            try manager.copyItem(at: file, to: staged)
            if manager.fileExists(atPath: destination.path) {
                _ = try manager.replaceItemAt(destination, withItemAt: staged)
            } else {
                try manager.moveItem(at: staged, to: destination)
            }
        }.value
    }

    static func defaultFilename(for post: BooruPost) -> String {
        let ext = normalizedExtension(post.normalizedFileExt)
        return "\(post.serverID)_\(post.id).\(ext)".replacingOccurrences(of: "/", with: "_")
    }

    static func contentType(for post: BooruPost) -> UTType {
        UTType(filenameExtension: normalizedExtension(post.normalizedFileExt)) ?? .data
    }

    /// Request Photos add access once; throws `photosDenied` if unavailable.
    static func ensurePhotosAccess() async throws {
#if canImport(Photos)
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch current {
        case .authorized, .limited:
            return
        case .notDetermined:
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                throw PostImageSaverError.photosDenied
            }
        default:
            throw PostImageSaverError.photosDenied
        }
#else
        throw PostImageSaverError.photosFailed
#endif
    }

    private static func normalizedExtension(_ ext: String) -> String {
        let trimmed = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? "jpg" : trimmed
    }

    private static func saveFileToPhotos(_ fileURL: URL, isVideo: Bool) async throws {
#if canImport(Photos)
        let resourceType: PHAssetResourceType = isVideo ? .video : .photo

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: resourceType, fileURL: fileURL, options: nil)
            } completionHandler: { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: error ?? PostImageSaverError.photosFailed)
                }
            }
        }
#else
        throw PostImageSaverError.photosFailed
#endif
    }
}

struct SavedImageDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.image, .jpeg, .png, .data] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw PostImageSaverError.missingImage
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
