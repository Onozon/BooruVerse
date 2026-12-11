import SwiftUI

/// Displays a post image without its own zoom/paging gestures.
/// Used inside LazyPager (iOS) / NSPageController (macOS) which own interaction.
struct GalleryPageImage: View {
    let post: BooruPost
    var imageOverride: PlatformImage?
    var fittedSize: CGSize?
    var loadPriority: RemoteImagePriority = .high
    var isActive: Bool = true
    @Binding var isMuted: Bool
    var showsMuteButton: Bool = false

    @State private var platformImage: PlatformImage?
    @State private var animated: AnimatedImageDecoder.Decoded?
    @State private var failed = false

    private var displayImage: PlatformImage? {
        imageOverride ?? platformImage
    }

    private var loadID: String {
        let url = post.playbackURL?.absoluteString ?? post.globalID
        return post.prefersAnimatedOriginal ? "\(url)|\(isActive)" : url
    }

    var body: some View {
        ZStack {
            Color.black
            mediaContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transaction { $0.animation = nil }
        .task(id: loadID) {
            await load()
        }
        .onChange(of: loadPriority) { _, priority in
            if priority == .high {
                RemoteImageLoaderBridge.boostPriority(for: post.viewerURL, to: .high, maxPixelSize: nil)
            }
        }
    }

    @ViewBuilder
    private var mediaContent: some View {
        if post.isVideo, let url = post.playbackURL {
            GalleryVideoPlayer(
                url: url,
                usesNativePlayer: post.usesNativeAVPlayer,
                isActive: isActive,
                isMuted: $isMuted,
                showsMuteButton: showsMuteButton
            )
        } else if let animated, animated.isAnimated {
            AnimatedFramesView(frames: animated.frames, durations: animated.durations, isActive: isActive)
        } else if let displayImage {
            displayImage.swiftUIImage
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

    private func load() async {
        failed = false
        animated = nil
        guard !post.isVideo else { return }

        if post.prefersAnimatedOriginal, let url = post.playbackURL {
            await loadPossiblyAnimated(url: url)
            return
        }

        guard let url = post.viewerURL else {
            platformImage = nil
            failed = true
            return
        }

        if let cached = await RemoteImageLoaderBridge.cachedImage(for: url) {
            guard !Task.isCancelled else { return }
            platformImage = cached
            return
        }

        if let preview = await RemoteImageLoaderBridge.cachedImage(
            for: post.previewURL,
            maxPixelSize: RemoteImageLoaderDefaults.thumbnailPixelSize
        ) {
            guard !Task.isCancelled else { return }
            platformImage = preview
        }

        let image = await RemoteImageLoaderBridge.load(url: url, priority: loadPriority)
        guard !Task.isCancelled else { return }
        if let image {
            platformImage = image
        } else {
            failed = platformImage == nil
        }
    }

    private func loadPossiblyAnimated(url: URL) async {
        if let preview = post.previewURL,
           let cached = await RemoteImageLoaderBridge.cachedImage(
            for: preview,
            maxPixelSize: RemoteImageLoaderDefaults.thumbnailPixelSize
           ) {
            guard !Task.isCancelled else { return }
            platformImage = cached
        }
        guard isActive, !Task.isCancelled else { return }
        let decoded = try? await AnimatedImageDecoder.load(from: url)
        guard !Task.isCancelled else { return }
        if let decoded, decoded.isAnimated {
            animated = decoded
        } else if let still = decoded?.still {
            platformImage = still
        } else {
            failed = platformImage == nil
        }
    }
}
