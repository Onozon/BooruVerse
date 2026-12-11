import SwiftUI

struct RemoteThumbnail: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    /// `nil` decodes at full resolution (viewer/sample quality). Default is feed-thumb size.
    var maxPixelSize: Int? = RemoteImageLoaderDefaults.thumbnailPixelSize

    @State private var image: Image?
    @State private var failed = false
    @State private var loadedRequest: Request?

    private struct Request: Hashable, Sendable {
        let url: URL?
        let maxPixelSize: Int?
    }

    var body: some View {
        GeometryReader { proxy in
            // Skip committing the decoded bitmap into a zero-sized layer (happens during
            // navigation pop / interactive back), which otherwise spams
            // "Failed to create WxH image slot" CoreAnimation errors.
            let hasValidSize = proxy.size.width > 1 && proxy.size.height > 1

            ZStack {
                Color.gray.opacity(0.12)

                if let image, loadedRequest == loadTaskID, hasValidSize {
                    image
                        .resizable()
                        .modifier(ThumbnailScaleMode(contentMode: contentMode))
                } else if failed, loadedRequest == loadTaskID {
                    Image(AppIcon.photo)
                        .appGlyph(size: 22)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .task(id: loadTaskID) {
            await load()
        }
    }

    private var loadTaskID: Request {
        Request(url: url, maxPixelSize: maxPixelSize)
    }

    private func load() async {
        let request = loadTaskID
        if loadedRequest != request {
            image = nil
            loadedRequest = request
        }
        failed = false

        guard let url = request.url else {
            failed = true
            return
        }

        let loaded = await RemoteImageLoaderBridge.load(url: url, maxPixelSize: request.maxPixelSize)
        guard !Task.isCancelled else { return }
        if let loaded {
            image = loaded.swiftUIImage
        } else if image == nil {
            failed = true
        }
    }
}

/// Compact gallery: show preview immediately, then upgrade on-screen cells to a capped feed-full size.
/// Scrolling away cancels the in-flight upgrade (preview stays).
struct ProgressiveRemoteImage: View {
    let previewURL: URL?
    let viewerURL: URL?
    var upgradesToViewer = false
    var contentMode: ContentMode = .fit
    var previewMaxPixelSize: Int? = RemoteImageLoaderDefaults.thumbnailPixelSize
    /// Decode cap for compact-feed upgrades (not true original / gallery full-res).
    var feedFullMaxPixelSize: Int? = RemoteImageLoaderDefaults.feedFullPixelSize

    @State private var image: Image?
    @State private var failed = false
    @State private var hasViewerQuality = false
    @State private var loadedRequest: Request?

    private struct Request: Hashable, Sendable {
        let previewURL: URL?
        let viewerURL: URL?
        let upgradesToViewer: Bool
        let previewMaxPixelSize: Int?
        let feedFullMaxPixelSize: Int?
    }

    var body: some View {
        GeometryReader { proxy in
            let hasValidSize = proxy.size.width > 1 && proxy.size.height > 1

            ZStack {
                Color.gray.opacity(0.12)

                if let image, loadedRequest == loadTaskID, hasValidSize {
                    image
                        .resizable()
                        .modifier(ThumbnailScaleMode(contentMode: contentMode))
                } else if failed, loadedRequest == loadTaskID {
                    Image(AppIcon.photo)
                        .appGlyph(size: 22)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .task(id: loadTaskID) {
            await loadPipeline()
        }
    }

    private var loadTaskID: Request {
        Request(
            previewURL: previewURL,
            viewerURL: viewerURL,
            upgradesToViewer: upgradesToViewer,
            previewMaxPixelSize: previewMaxPixelSize,
            feedFullMaxPixelSize: feedFullMaxPixelSize
        )
    }

    private func loadPipeline() async {
        let request = loadTaskID
        if loadedRequest != request {
            loadedRequest = request
            image = nil
            hasViewerQuality = false
        }
        failed = false
        guard !hasViewerQuality else { return }

        // Prefer cached feed-full quality when reappearing on screen.
        if upgradesToViewer,
           let viewerURL,
           let cachedViewer = await RemoteImageLoaderBridge.cachedImage(
               for: viewerURL,
               maxPixelSize: feedFullMaxPixelSize
           )
        {
            guard !Task.isCancelled else { return }
            image = cachedViewer.swiftUIImage
            hasViewerQuality = true
            return
        }

        if let previewURL,
           let preview = await RemoteImageLoaderBridge.load(url: previewURL, maxPixelSize: previewMaxPixelSize) {
            guard !Task.isCancelled else { return }
            image = preview.swiftUIImage
            guard upgradesToViewer, viewerURL != previewURL else { return }
        }

        guard !Task.isCancelled else { return }
        guard let viewerURL, viewerURL != previewURL else {
            failed = image == nil
            return
        }

        let pixelSize = upgradesToViewer ? feedFullMaxPixelSize : previewMaxPixelSize
        let loaded = await RemoteImageLoaderBridge.load(url: viewerURL, maxPixelSize: pixelSize)
        guard !Task.isCancelled else { return }
        if let loaded {
            image = loaded.swiftUIImage
            hasViewerQuality = upgradesToViewer
        } else {
            failed = image == nil
        }
    }
}

private struct ThumbnailScaleMode: ViewModifier {
    let contentMode: ContentMode

    func body(content: Content) -> some View {
        switch contentMode {
        case .fill:
            content.scaledToFill()
        case .fit:
            content.scaledToFit()
        @unknown default:
            content.scaledToFill()
        }
    }
}
