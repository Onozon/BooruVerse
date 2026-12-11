import Foundation
import SwiftUI
import ImageIO

#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage
#endif

enum RemoteImagePriority: Int, Sendable, Comparable {
    case background = 0
    case visible = 1
    case high = 2

    nonisolated static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

nonisolated enum RemoteImageLoaderDefaults {
    /// Grid / compact preview decode size.
    static let thumbnailPixelSize = 480
    /// Compact-feed upgrade size (viewer URL, but capped so fewer huge bitmaps stay resident).
    static let feedFullPixelSize = 1_600
    static let previewCacheCountLimit = 360
    static let previewCacheCostLimit = 64 * 1024 * 1024
    static let fullCacheCountLimit = 48
    static let fullCacheCostLimit = 48 * 1024 * 1024
}

actor RemoteImageLoader {
    static let shared = RemoteImageLoader()

    /// Dedicated session for image downloads: fail fast on stalled connections (e.g. HTTP/3
    /// over a VPN) so we can retry over the fallback path instead of hanging on defaults.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 45
        config.httpMaximumConnectionsPerHost = 6
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// Preview / thumbnail bitmaps (many, smaller).
    private let previewCache: NSCache<NSString, CacheBox> = {
        let cache = NSCache<NSString, CacheBox>()
        cache.countLimit = RemoteImageLoaderDefaults.previewCacheCountLimit
        cache.totalCostLimit = RemoteImageLoaderDefaults.previewCacheCostLimit
        return cache
    }()

    /// Full / feed-upgrade bitmaps (fewer, larger).
    private let fullCache: NSCache<NSString, CacheBox> = {
        let cache = NSCache<NSString, CacheBox>()
        cache.countLimit = RemoteImageLoaderDefaults.fullCacheCountLimit
        cache.totalCostLimit = RemoteImageLoaderDefaults.fullCacheCostLimit
        return cache
    }()

    private let maxConcurrentDownloads = 6

    private var requests: [String: DownloadRequest] = [:]
    private var pendingKeys: [String] = []
    private var activeDownloads = 0

    private struct DownloadRequest {
        let id = UUID()
        let url: URL
        let maxPixelSize: Int?
        var priority: RemoteImagePriority
        var waiters: [UUID: DownloadWaiter]
        var task: Task<Void, Never>?
    }

    private struct DownloadWaiter {
        let continuation: CheckedContinuation<PlatformImage?, Never>
        let progressHandler: (@Sendable (Double) -> Void)?
    }

    func evict(url: URL?) {
        guard let url else { return }
        let fullKey = cacheKey(for: url, maxPixelSize: nil)
        fullCache.removeObject(forKey: fullKey)
        previewCache.removeObject(forKey: cacheKey(for: url, maxPixelSize: RemoteImageLoaderDefaults.thumbnailPixelSize))
        fullCache.removeObject(forKey: cacheKey(for: url, maxPixelSize: RemoteImageLoaderDefaults.feedFullPixelSize))
        previewCache.removeObject(forKey: fullKey)
    }

    /// Drops decoded bitmaps so inactive tabs don't keep thumbnails resident.
    /// In-flight downloads and URLCache are left alone — reload is cheap from disk/network cache.
    func purgeDecodedImages() {
        previewCache.removeAllObjects()
        fullCache.removeAllObjects()
        GalleryDebug.log("purged decoded image cache")
    }

    func cachedImage(for url: URL?, maxPixelSize: Int? = nil) -> PlatformImage? {
        guard let url else { return nil }
        let key = cacheKey(for: url, maxPixelSize: maxPixelSize)
        if isFullQuality(maxPixelSize) {
            return fullCache.object(forKey: key)?.image
                ?? previewCache.object(forKey: key)?.image
        }
        return previewCache.object(forKey: key)?.image
    }

    func boostPriority(for url: URL?, to priority: RemoteImagePriority, maxPixelSize: Int?) {
        guard let url else { return }
        let key = taskKey(for: url, maxPixelSize: maxPixelSize)
        guard let currentPriority = requests[key]?.priority, currentPriority < priority else { return }
        requests[key]?.priority = priority
    }

    func load(
        url: URL,
        priority: RemoteImagePriority = .visible,
        maxPixelSize: Int? = nil,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async -> PlatformImage? {
        guard !Task.isCancelled else { return nil }
        if let cached = cachedImage(for: url, maxPixelSize: maxPixelSize) {
            GalleryDebug.log("cache hit", url: url)
            return cached
        }

        let key = taskKey(for: url, maxPixelSize: maxPixelSize)
        let waiterID = UUID()
        let result: PlatformImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }

                let waiter = DownloadWaiter(continuation: continuation, progressHandler: progressHandler)
                if let request = requests[key] {
                    requests[key]?.waiters[waiterID] = waiter
                    boostPriority(for: url, to: priority, maxPixelSize: maxPixelSize)
                    if request.task != nil {
                        progressHandler?(0.05)
                    }
                } else {
                    requests[key] = DownloadRequest(
                        url: url, maxPixelSize: maxPixelSize, priority: priority, waiters: [waiterID: waiter]
                    )
                    pendingKeys.append(key)
                    startDownloads()
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, id: waiterID) }
        }
        return Task.isCancelled ? nil : result
    }

    private func cancelWaiter(key: String, id: UUID) {
        guard let waiter = requests[key]?.waiters.removeValue(forKey: id) else { return }
        if let request = requests[key], request.waiters.isEmpty {
            requests[key] = nil
            if let task = request.task {
                task.cancel()
            } else {
                pendingKeys.removeAll { $0 == key }
            }
        }
        waiter.continuation.resume(returning: nil)
    }

    private func startDownloads() {
        while activeDownloads < maxConcurrentDownloads, !pendingKeys.isEmpty {
            // Prefer visible work and preserve enqueue order within each priority.
            var nextIndex = pendingKeys.startIndex
            for index in pendingKeys.indices {
                let priority = requests[pendingKeys[index]]?.priority ?? .background
                let nextPriority = requests[pendingKeys[nextIndex]]?.priority ?? .background
                if priority > nextPriority {
                    nextIndex = index
                }
            }
            let key = pendingKeys.remove(at: nextIndex)
            guard let request = requests[key] else { continue }

            let id = request.id
            let url = request.url
            let maxPixelSize = request.maxPixelSize
            activeDownloads += 1
            for waiter in request.waiters.values {
                waiter.progressHandler?(0.05)
            }
            requests[key]?.task = Task(priority: request.priority == .background ? .utility : .userInitiated) {
                let image = await Self.downloadAndDecode(from: url, maxPixelSize: maxPixelSize)
                self.finishDownload(key: key, id: id, image: image)
            }
        }
    }

    private func finishDownload(key: String, id: UUID, image: PlatformImage?) {
        activeDownloads -= 1
        defer { startDownloads() }

        // A cancelled request can finish after a new request for the same image has arrived.
        guard let request = requests[key], request.id == id else { return }
        requests[key] = nil
        if let image {
            store(image, forKey: key as NSString, maxPixelSize: request.maxPixelSize)
            GalleryDebug.log("download ok", url: request.url)
        } else {
            GalleryDebug.log("download failed", url: request.url)
        }
        for waiter in request.waiters.values {
            waiter.continuation.resume(returning: image)
        }
    }

    private func store(_ image: PlatformImage, forKey key: NSString, maxPixelSize: Int?) {
        let box = CacheBox(image: image)
        let cost = Self.cacheCost(for: image)
        if isFullQuality(maxPixelSize) {
            fullCache.setObject(box, forKey: key, cost: cost)
        } else {
            previewCache.setObject(box, forKey: key, cost: cost)
        }
    }

    private func isFullQuality(_ maxPixelSize: Int?) -> Bool {
        maxPixelSize == nil || maxPixelSize == RemoteImageLoaderDefaults.feedFullPixelSize
    }

    private func cacheKey(for url: URL, maxPixelSize: Int?) -> NSString {
        taskKey(for: url, maxPixelSize: maxPixelSize) as NSString
    }

    private func taskKey(for url: URL, maxPixelSize: Int?) -> String {
        if let maxPixelSize {
            return "\(url.absoluteString)|thumb\(maxPixelSize)"
        }
        return url.absoluteString
    }

    private static func downloadAndDecode(
        from url: URL,
        maxPixelSize: Int?
    ) async -> PlatformImage? {
        var request = URLRequest(url: url)
        request.setValue("BooruVerse/1.0", forHTTPHeaderField: "User-Agent")
        // Some CDNs (e.g. Gelbooru) reject hotlinked images with a 302 redirect unless a
        // same-origin Referer is present. Harmless for hosts that don't check it.
        if let scheme = url.scheme, let host = url.host {
            request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
        }

        guard let data = await fetchDataWithRetry(request: request), !Task.isCancelled else { return nil }
        let decode = Task.detached(priority: .utility) { () -> PlatformImage? in
            guard !Task.isCancelled else { return nil }
            return Self.decodeImageData(data, maxPixelSize: maxPixelSize)
        }
        return await withTaskCancellationHandler {
            await decode.value
        } onCancel: {
            decode.cancel()
        }
    }

    /// Fetches image data, retrying once on transient network errors (timeouts, dropped
    /// connections) that commonly occur when an HTTP/3 connection stalls behind a VPN.
    private static func fetchDataWithRetry(request: URLRequest, attempts: Int = 2) async -> Data? {
        for attempt in 0..<attempts {
            if Task.isCancelled { return nil }
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    return nil
                }
                return data
            } catch is CancellationError {
                return nil
            } catch {
                if Task.isCancelled { return nil }
                if attempt < attempts - 1, isTransientNetworkError(error) {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    continue
                }
                return nil
            }
        }
        return nil
    }

    private static func isTransientNetworkError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    private static func decodeImageData(_ data: Data, maxPixelSize: Int?) -> PlatformImage? {
        guard data.count > 64 else { return nil }

        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }

        let imageCount = CGImageSourceGetCount(source)
        guard imageCount > 0 else { return nil }

        // Only run the (expensive, log-spammy) thumbnail scanner when the image is actually
        // larger than the requested size. Otherwise decode the image directly.
        var shouldDownsample = false
        if let maxPixelSize, maxPixelSize > 0 {
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
                let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
                shouldDownsample = pixelWidth <= 0 || pixelHeight <= 0 || max(pixelWidth, pixelHeight) > maxPixelSize
            } else {
                // Unknown dimensions: fall back to downsampling to bound memory.
                shouldDownsample = true
            }
        }

        // `ShouldCacheImmediately` forces ImageIO to produce a fully-decoded bitmap on this
        // background thread, so Core Animation never has to decode lazily on the main thread
        // at draw time (the source of scroll stutter and "cannot add handler" spam).
        if shouldDownsample, let maxPixelSize {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return platformImage(from: thumbnail)
            }
            return nil
        }

        let decodeOptions: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary) else {
            return nil
        }

        return platformImage(from: cgImage)
    }

    private static func platformImage(from cgImage: CGImage) -> PlatformImage {
#if canImport(UIKit)
        UIImage(cgImage: cgImage)
#else
        let size = NSSize(width: cgImage.width, height: cgImage.height)
        return NSImage(cgImage: cgImage, size: size)
#endif
    }

    private static func cacheCost(for image: PlatformImage) -> Int {
        // Prefer raw bitmap byte size. Never use NSImage.tiffRepresentation for cost —
        // that re-encodes the whole image on every cache insert (very expensive on macOS).
#if canImport(UIKit)
        guard let cgImage = image.cgImage else { return 1 }
        return max(cgImage.bytesPerRow * cgImage.height, 1)
#else
        var rect = CGRect(origin: .zero, size: image.size)
        if let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            return max(cgImage.bytesPerRow * cgImage.height, 1)
        }
        // Fallback when no CGImage is available yet (rare for our decode path).
        let pixelCount = max(Int(image.size.width * image.size.height), 1)
        return pixelCount * 4
#endif
    }

    private final class CacheBox: NSObject {
        let image: PlatformImage
        init(image: PlatformImage) { self.image = image }
    }
}

extension PlatformImage {
    var swiftUIImage: Image {
#if canImport(UIKit)
        Image(uiImage: self)
#else
        Image(nsImage: self)
#endif
    }
}

extension BooruPost {
    var aspectRatio: CGFloat {
        guard width > 0, height > 0 else { return 1 }
        return CGFloat(width) / CGFloat(height)
    }
}

enum RemoteImageLoaderBridge {
    static var defaultThumbnailPixelSize: Int { RemoteImageLoaderDefaults.thumbnailPixelSize }

    static func cachedImage(for url: URL?, maxPixelSize: Int? = nil) async -> PlatformImage? {
        await RemoteImageLoader.shared.cachedImage(for: url, maxPixelSize: maxPixelSize)
    }

    nonisolated static func purgeDecodedImages() {
        Task {
            await RemoteImageLoader.shared.purgeDecodedImages()
        }
    }

    static func load(
        url: URL,
        priority: RemoteImagePriority = .visible,
        maxPixelSize: Int? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async -> PlatformImage? {
        await RemoteImageLoader.shared.load(
            url: url,
            priority: priority,
            maxPixelSize: maxPixelSize,
            progressHandler: progress
        )
    }

    nonisolated static func boostPriority(
        for url: URL?,
        to priority: RemoteImagePriority = .visible,
        maxPixelSize: Int? = RemoteImageLoaderDefaults.thumbnailPixelSize
    ) {
        guard let url else { return }
        Task {
            await RemoteImageLoader.shared.boostPriority(for: url, to: priority, maxPixelSize: maxPixelSize)
        }
    }
}
