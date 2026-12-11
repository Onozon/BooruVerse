import ImageIO
import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Decodes GIF / animated WebP / APNG into timed frames. Single-frame files are stills.
nonisolated enum AnimatedImageDecoder {
    private static let maxFrames = 240
    private static let frameBudget = 32 * 1_024 * 1_024

    struct Decoded: Sendable {
        var frames: [CGImage]
        var durations: [Double]
        var still: PlatformImage?

        var isAnimated: Bool { frames.count > 1 }
    }

    static func load(from url: URL) async throws -> Decoded? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        for (header, value) in RemoteMediaFiles.httpHeaders(for: url) {
            request.setValue(value, forHTTPHeaderField: header)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else {
            return nil
        }
        try Task.checkCancellation()
        let decodeTask = Task.detached(priority: .userInitiated) { decode(data) }
        return await withTaskCancellationHandler {
            await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
    }

    static func decode(_ data: Data) -> Decoded? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        if count == 1 {
            guard let image = stillImage(from: source, index: 0) else { return nil }
            return Decoded(frames: [], durations: [], still: image)
        }

        let frameStep = (count - 1) / maxFrames + 1
        let retainedCount = (count - 1) / frameStep + 1
        // Budget for high bit depth and row padding. Skipped frames still contribute to the timing.
        let pixelLimit = min(1_600, Int(sqrt(Double(frameBudget / retainedCount / 16))))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelLimit,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        var frames: [CGImage] = []
        var durations: [Double] = []
        frames.reserveCapacity(retainedCount)
        durations.reserveCapacity(retainedCount)

        for index in 0..<count {
            guard !Task.isCancelled else { return nil }
            let duration = frameDuration(source: source, index: index)
            if index.isMultiple(of: frameStep),
               let frame = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) {
                frames.append(frame)
                durations.append(duration)
            } else if let last = durations.indices.last {
                durations[last] += duration
            }
        }

        guard frames.count > 1 else {
            let still = frames.first.flatMap { platformImage(from: $0) } ?? stillImage(from: source, index: 0)
            return Decoded(frames: [], durations: [], still: still)
        }

        return Decoded(frames: frames, durations: durations, still: platformImage(from: frames[0]))
    }

    private static func stillImage(from source: CGImageSource, index: Int) -> PlatformImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let cg = CGImageSourceCreateImageAtIndex(source, index, options) else { return nil }
        return platformImage(from: cg)
    }

    private static func platformImage(from cg: CGImage) -> PlatformImage {
#if canImport(UIKit)
        UIImage(cgImage: cg)
#else
        NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
#endif
    }

    private static func frameDuration(source: CGImageSource, index: Int) -> Double {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] else {
            return 0.1
        }

        let nestedKeys = ["{GIF}", "{PNG}", "{WebP}", "{HEICS}"]
        for nestedKey in nestedKeys {
            guard let dict = properties[nestedKey] as? [String: Any] else { continue }
            if let unclamped = dict["UnclampedDelayTime"] as? Double, unclamped > 0 {
                return unclamped < 0.011 ? 0.1 : unclamped
            }
            if let clamped = dict["DelayTime"] as? Double, clamped > 0 {
                return clamped < 0.011 ? 0.1 : clamped
            }
        }

        return 0.1
    }
}

struct AnimatedFramesView: View {
    let frames: [CGImage]
    let durations: [Double]
    var isActive: Bool = true

    @State private var index = 0

    var body: some View {
        Group {
            if frames.indices.contains(index) {
                Image(decorative: frames[index], scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(isActive)-\(frames.count)") {
            guard isActive, frames.count > 1, durations.count == frames.count else { return }
            index = 0
            while !Task.isCancelled {
                let delay = durations[index]
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                index = (index + 1) % frames.count
            }
        }
    }
}

/// Loads `playbackURL` and shows animation when ImageIO reports multiple frames.
struct AnimatedOrStillRemoteImage: View {
    let url: URL
    var previewURL: URL?
    var isActive: Bool = true
    var onLoaded: (() -> Void)?

    @State private var decoded: AnimatedImageDecoder.Decoded?
    @State private var preview: PlatformImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black
            if let decoded, decoded.isAnimated {
                AnimatedFramesView(frames: decoded.frames, durations: decoded.durations, isActive: isActive)
            } else if let still = decoded?.still ?? preview {
                still.swiftUIImage
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if failed {
                ContentUnavailableView("Image Unavailable", image: AppIcon.photo)
                    .foregroundStyle(.white)
            } else {
                ProgressView()
                    .tint(.white)
            }
        }
        .task(id: "\(url.absoluteString)|\(isActive)") {
            await load()
        }
    }

    private func load() async {
        failed = false
        decoded = nil

        if let previewURL,
           let cached = await RemoteImageLoaderBridge.cachedImage(
            for: previewURL,
            maxPixelSize: RemoteImageLoaderDefaults.thumbnailPixelSize
           ) {
            guard !Task.isCancelled else { return }
            preview = cached
        }
        guard isActive, !Task.isCancelled else { return }
        let result = try? await AnimatedImageDecoder.load(from: url)
        guard !Task.isCancelled else { return }
        if let result {
            decoded = result
            onLoaded?()
        } else {
            failed = preview == nil
        }
    }
}
