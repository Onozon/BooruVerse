import SwiftUI

struct PostResultsView: View {
    @Bindable var model: BrowseViewModel
    @Binding var preferredCompactColumn: NavigationSplitViewColumn
    let tilingMode: GalleryTilingMode
    var scaleSection: GalleryScaleSection = .browse
    var showsSidebarToggle = true
    /// Browse-only: random post next to the compact sidebar control.
    var showsRandomPostButton = false
    /// Enable edge-swipe to open sidebar even when the Search toolbar button is hidden (Favorites).
    var enablesCompactSidebarSwipe = false
    var navigationTitle = "Posts"
    /// When false (inactive keep-alive tab), skip toolbar items so they don't leak into the window.
    var isActive = true
    var contributesToolbar = true
    /// When set, scroll to this post after the list is ready (feed session restore).
    var restoredScrollPostID: String? = nil
    var onVisiblePostChange: ((String) -> Void)? = nil

    @Environment(GalleryCoordinator.self) private var gallery
    @Environment(PeekCoordinator.self) private var peek
    @Environment(AppSettingsStore.self) private var settings
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var scrollRequest: String?
    @State private var suppressGridScroll = false
    @State private var widthUpdateToken = 0
    @State private var didRestoreScroll = false
    /// IDs of cells currently reported visible, independent of their position in the feed.
    @State private var visiblePostIDs: Set<String> = []
    @State private var freezeVisibilityTracking = false
    @State private var pinchBaseExtent: CGFloat?
    @State private var liveExtentOverride: CGFloat?
    @State private var lastContentWidth: CGFloat = 0
    @State private var keyboardPostID: String?
    @FocusState private var gridFocused: Bool

    private var isCompactWidth: Bool {
        horizontalSizeClass == .compact
    }

    private var storedExtent: CGFloat {
        settings.tileExtent(for: scaleSection)
    }

    private var activeExtent: CGFloat {
        liveExtentOverride ?? storedExtent
    }

    var body: some View {
        // Observe store so pinch-persisted extents / tiling mode refresh the grid.
        let _ = settings.revision

        VStack(spacing: 0) {
            if let errorMessage = model.errorMessage, !model.posts.isEmpty {
                Label(errorMessage, appIcon: AppIcon.error)
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .padding()
            }

            postsScrollArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .focusable(isActive && !gallery.isPresented && !peek.isPresented)
                .focused($gridFocused)
                .focusEffectDisabled()
                .onKeyPress { press in
                    guard isActive, !gallery.isPresented, !peek.isPresented else {
                        return .ignored
                    }
                    return handleGridKeyPress(press)
                }
                // Restore grid focus after immersive overlays; avoid stealing from search fields on appear.
                .onChange(of: gallery.isPresented) { _, open in
                    if !open, isActive { gridFocused = true }
                }
                .onChange(of: peek.isPresented) { _, open in
                    if !open, isActive { gridFocused = true }
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
#if os(macOS)
        .navigationTitle("")
#else
        .navigationTitle(isCompactWidth ? navigationTitle : "")
#endif
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(showsSidebarToggle && isCompactWidth)
        .toolbar(isCompactWidth ? .automatic : .hidden, for: .navigationBar)
        .toolbarBackground(.background, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
#endif
        // Hide system split-view toggle everywhere — Feed must never show it.
        .hideSystemSidebarToggle(true)
        .modifier(CompactSidebarPresentGesture(
            preferredCompactColumn: $preferredCompactColumn,
            isEnabled: showsSidebarToggle || enablesCompactSidebarSwipe
        ))
        .toolbar {
            if contributesToolbar {
                if showsSidebarToggle, isCompactWidth {
                    ToolbarItem(placement: .navigation) {
                        Button {
                            preferredCompactColumn = .sidebar
                        } label: {
                            Label("Search", appIcon: AppIcon.sidebar)
                        }
                    }
                    if showsRandomPostButton {
                        ToolbarItem(placement: .navigation) {
                            RandomPostButton(model: model, usesChromeBubble: false)
                        }
                    }
                }

                ToolbarItem(placement: .automatic) {
                    if model.isLoading || model.isLoadingMore {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    SelectionChromeView()
                    Button {
                        Task { await model.refreshPosts() }
                    } label: {
                        Label("Refresh", appIcon: AppIcon.refresh)
                    }
                    .disabled(model.isLoading)
                }
            }
        }
    }

    @ViewBuilder
    private var postsScrollArea: some View {
        if model.isLoading {
            ProgressView(loadingTitle)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geometry in
                let stableWidth = geometry.size.width
                let contentWidth = max(0, stableWidth - GalleryLayoutMetrics.gridPadding * 2)

                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 0) {
                            if model.posts.isEmpty {
                                emptyResults
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 48)
                            } else {
                                let widthBucket = Int((contentWidth / 8).rounded())
                                let extentBucket = Int((activeExtent / 4).rounded())
                                galleryContent(contentWidth: contentWidth)
                                    .frame(width: contentWidth, alignment: .topLeading)
                                    .padding(GalleryLayoutMetrics.gridPadding)
                                    // Sidebar toggle and window resize both change width —
                                    // animate the reflow like the split-view sidebar does.
                                    .animation(.easeInOut(duration: 0.28), value: widthBucket)
                                    .animation(.easeInOut(duration: 0.2), value: extentBucket)

                                if model.isLoadingMore {
                                    ProgressView()
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 16)
                                } else if model.needsMorePostsAction {
                                    loadMoreButton
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 16)
                                }
                            }
                        }
                        .frame(width: stableWidth, alignment: .topLeading)
                    }
                    .simultaneousGesture(thumbScalePinch(contentWidth: contentWidth))
                    .onChange(of: scrollRequest) { _, postID in
                        guard let postID else { return }
                        scrollToPost(postID, using: proxy)
                        scrollRequest = nil
                    }
                    .onChange(of: model.listGeneration) { _, _ in
                        didRestoreScroll = false
                    }
                    .onAppear {
                        lastContentWidth = contentWidth
                        restoreScrollIfNeeded()
                    }
                    .onChange(of: model.posts.count) { _, _ in
                        restoreScrollIfNeeded()
                    }
                    .onChange(of: gallery.isPresented) { wasPresented, isPresented in
                        // After closing the viewer, snap the grid to the last viewed post.
                        guard wasPresented, !isPresented else { return }
                        if let returnID = gallery.consumeReturnPostID(),
                           model.index(ofPostID: returnID) != nil {
                            onVisiblePostChange?(returnID)
                            scrollRequest = returnID
                        }
                    }
                    .refreshable {
                        await model.refreshPosts()
                    }
                }
                .onChange(of: geometry.size.width) { _, newWidth in
                    lastContentWidth = max(0, newWidth - GalleryLayoutMetrics.gridPadding * 2)
                    // Compact↔wide is handled below; avoid cancelling that restore via token races.
                    guard !freezeVisibilityTracking else { return }
                    suppressGridScrollDuringResize()
                }
                .onChange(of: isCompactWidth) { _, isCompact in
                    handleCompactLayoutChange(isCompact: isCompact)
                }
            }
        }
    }

    private func thumbScalePinch(contentWidth: CGFloat) -> some Gesture {
        MagnificationGesture()
            .onChanged { magnification in
                let base = pinchBaseExtent ?? storedExtent
                if pinchBaseExtent == nil {
                    pinchBaseExtent = storedExtent
                }
                let raw = base * magnification
                liveExtentOverride = GalleryThumbScale.clamp(
                    raw,
                    contentWidth: contentWidth,
                    isCompact: isCompactWidth
                )
            }
            .onEnded { magnification in
                let base = pinchBaseExtent ?? storedExtent
                let raw = base * magnification
                let snapped = GalleryThumbScale.snap(
                    raw,
                    contentWidth: contentWidth > 0 ? contentWidth : lastContentWidth,
                    isCompact: isCompactWidth
                )
                settings.setTileExtent(snapped, for: scaleSection)
                liveExtentOverride = nil
                pinchBaseExtent = nil
            }
    }

    private func restoreScrollIfNeeded() {
        guard !didRestoreScroll else { return }
        guard let restoredScrollPostID else { return }
        guard model.index(ofPostID: restoredScrollPostID) != nil else { return }
        didRestoreScroll = true
        scrollRequest = restoredScrollPostID
    }

    private func handleCompactLayoutChange(isCompact: Bool) {
        // Capture the topmost visible post BEFORE freezing — appear storms during
        // LazyVStack rebuild otherwise rewrite the anchor to near the list end.
        let leadingVisibleID = leadingVisiblePostID()
        let baseID = leadingVisibleID ?? restoredScrollPostID

        freezeVisibilityTracking = true
        suppressGridScroll = true
        visiblePostIDs.removeAll()
        widthUpdateToken += 1
        let token = widthUpdateToken

        let targetID: String?
        if isCompact, let baseID, let idx = model.index(ofPostID: baseID) {
            // Compact chrome covers more of the top — nudge a few posts forward so the
            // previously visible row stays in the open viewport.
            let nudged = min(idx + 5, max(model.posts.count - 1, 0))
            targetID = model.posts.indices.contains(nudged) ? model.posts[nudged].globalID : baseID
        } else {
            targetID = baseID
        }

        if let targetID {
            onVisiblePostChange?(targetID)
        }

        func applyRestore() {
            guard token == widthUpdateToken else { return }
            suppressGridScroll = false
            if let targetID {
                scrollRequest = targetID
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: applyRestore)
        // Second pass after LazyVStack has materialized nearby cells.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            applyRestore()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                guard token == widthUpdateToken else { return }
                freezeVisibilityTracking = false
            }
        }
    }

    private func suppressGridScrollDuringResize() {
        suppressGridScroll = true
        scrollRequest = nil
        widthUpdateToken += 1
        let token = widthUpdateToken

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard token == widthUpdateToken else { return }
            suppressGridScroll = false
        }
    }

    @ViewBuilder
    private func galleryContent(contentWidth: CGFloat) -> some View {
        let preferredWidth = GalleryThumbScale.preferredTileWidth(
            extent: activeExtent,
            tilingMode: tilingMode
        )
        let maxColumns = GalleryThumbScale.maxColumns(isCompact: isCompactWidth)
        let columnCount = GalleryLayoutEngine.columnCount(
            for: contentWidth,
            preferredTileWidth: preferredWidth,
            maxColumns: maxColumns
        )
        let columnWidth = GalleryLayoutEngine.columnWidth(for: contentWidth, columnCount: columnCount)
        // Progressive full-width upgrade when showing a single large column.
        let upgradesToViewer = columnCount == 1

        switch tilingMode {
        case .adaptive:
            adaptiveGallery(
                columnCount: columnCount,
                columnWidth: columnWidth,
                contentWidth: contentWidth,
                upgradesToViewer: upgradesToViewer
            )
        case .columns:
            columnsGallery(
                columnCount: columnCount,
                columnWidth: columnWidth,
                upgradesToViewer: upgradesToViewer
            )
        }
    }

    private func adaptiveGallery(
        columnCount: Int,
        columnWidth: CGFloat,
        contentWidth: CGFloat,
        upgradesToViewer: Bool
    ) -> some View {
        let columns = Array(
            repeating: GridItem(.flexible(minimum: 0), spacing: GalleryLayoutMetrics.spacing),
            count: max(columnCount, 1)
        )
        return LazyVGrid(columns: columns, spacing: GalleryLayoutMetrics.spacing) {
            ForEach(model.posts, id: \.globalID) { post in
                postCell(for: post, tileWidth: columnWidth, upgradesToViewer: upgradesToViewer)
            }
        }
        .frame(width: contentWidth, alignment: .topLeading)
    }

    private func columnsGallery(
        columnCount: Int,
        columnWidth: CGFloat,
        upgradesToViewer: Bool
    ) -> some View {
        ColumnsMasonryGallery(
            posts: model.posts,
            postsRevision: model.postsRevision,
            columnCount: columnCount,
            columnWidth: columnWidth,
            upgradesToViewer: upgradesToViewer,
            onTap: { openGallery(post: $0) },
            onLongPress: { openPeek(for: $0) },
            onSelectToggle: { SelectionStore.shared.toggle($0) },
            onAppearPost: { handlePostAppear(for: $0) },
            onDisappearPost: { handlePostDisappear(for: $0) }
        )
        .equatable()
    }

    @ViewBuilder
    private func postCell(
        for post: BooruPost,
        tileWidth: CGFloat? = nil,
        upgradesToViewer: Bool
    ) -> some View {
        PostThumbnailCell(
            post: post,
            tileWidth: tileWidth,
            upgradesToViewer: upgradesToViewer,
            onTap: { openGallery(post: post) },
            onLongPress: { openPeek(for: post) },
            onSelectToggle: { SelectionStore.shared.toggle(post) }
        )
        .id(post.globalID)
        .onAppear {
            handlePostAppear(for: post)
        }
        .onDisappear {
            handlePostDisappear(for: post)
        }
    }

    private func handlePostAppear(for post: BooruPost) {
        guard isActive else { return }
        guard let index = model.index(ofPostID: post.globalID) else { return }

        if !freezeVisibilityTracking {
            visiblePostIDs.insert(post.globalID)
            if let onVisiblePostChange, let leading = leadingVisiblePostID() {
                onVisiblePostChange(leading)
            }
        }

        if index % BrowseViewModel.pageSize == 0 {
            model.setVisiblePage(model.pageNumber(forPostAt: index))
        }
        if index >= model.posts.count - 8, model.hasMorePages, !model.needsMorePostsAction {
            Task { await model.loadMorePosts() }
        }
    }

    private func handlePostDisappear(for post: BooruPost) {
        guard isActive else { return }
        guard !freezeVisibilityTracking else { return }
        visiblePostIDs.remove(post.globalID)
        if let onVisiblePostChange, let leading = leadingVisiblePostID() {
            onVisiblePostChange(leading)
        }
    }

    private func leadingVisiblePostID() -> String? {
        var leading: (id: String, index: Int)?
        for id in visiblePostIDs {
            guard let index = model.index(ofPostID: id), index < (leading?.index ?? Int.max) else { continue }
            leading = (id, index)
        }
        return leading?.id
    }

    private func scrollToPost(_ postID: String, using proxy: ScrollViewProxy) {
        guard model.index(ofPostID: postID) != nil else { return }

        Task { @MainActor in
            // Wait out resize suppression (compact↔regular) so we don't no-op the restore.
            for _ in 0..<10 where suppressGridScroll {
                try? await Task.sleep(for: .milliseconds(40))
            }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(16))
            guard model.index(ofPostID: postID) != nil else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                // Center-ish anchor avoids the “two posts above” drift of `.top`.
                proxy.scrollTo(postID, anchor: UnitPoint(x: 0.5, y: 0.2))
            }
        }
    }

    private var loadingTitle: String {
        model.mode == .favorites ? "Loading favorites…" : "Loading posts…"
    }

    @ViewBuilder
    private var emptyResults: some View {
        if model.isLoadingMore {
            ProgressView(loadingTitle)
        } else if let errorMessage = model.errorMessage {
            ContentUnavailableView {
                Label("Couldn't Load Posts", appIcon: AppIcon.error)
            } description: {
                Text(errorMessage)
            } actions: {
                if model.needsMorePostsAction {
                    loadMoreButton
                } else {
                    Button("Retry") {
                        Task { await model.refreshPosts() }
                    }
                }
            }
        } else if model.needsMorePostsAction {
            ContentUnavailableView {
                Label(emptyStateTitle, systemImage: emptyStateIcon)
            } description: {
                Text(emptyStateDescription)
            } actions: {
                loadMoreButton
            }
        } else {
            ContentUnavailableView {
                Label {
                    Text(emptyStateTitle)
                } icon: {
                    Image(AppIcon.empty)
                        .appGlyph(size: 64)
                }
            } description: {
                Text(emptyStateDescription)
            }
        }
    }

    private var loadMoreButton: some View {
        Button(model.errorMessage == nil ? "Load More" : "Retry") {
            Task { await model.loadMorePosts() }
        }
    }

    private var emptyStateTitle: String {
        model.mode == .favorites ? "No Favorites" : "No Posts"
    }

    private var emptyStateDescription: String {
        if model.mode == .favorites {
            return "Add posts to favorites from the gallery or preview."
        }
        return model.tagQuery.isEmpty
            ? "Try searching with tags."
            : "No results for these tags."
    }

    private func openGallery(post: BooruPost) {
        peek.dismiss()
        keyboardPostID = post.globalID
        onVisiblePostChange?(post.globalID)
        withAnimation(.easeInOut(duration: 0.25)) {
            gallery.open(model: model, postID: post.globalID)
        }
    }

    private func openPeek(for post: BooruPost) {
        keyboardPostID = post.globalID
        peek.open(model: model, postID: post.globalID)
    }

    private func handleGridKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard let action = GridKeyboard.action(for: press) else { return .ignored }
        switch action {
        case .move(let delta):
            moveKeyboardCursor(by: delta)
        case .moveVertical(let direction):
            moveKeyboardCursor(by: direction * max(estimatedColumnCount(), 1))
        case .open:
            if let post = keyboardPost() {
                openGallery(post: post)
            }
        case .peek:
            if let post = keyboardPost() {
                openPeek(for: post)
            }
        case .favorite:
            if let post = keyboardPost() {
                model.toggleFavorite(post)
            }
        case .clearSelection:
            if SelectionStore.shared.isEmpty {
                return .ignored
            }
            SelectionStore.shared.clear()
        case .selectVisible:
            selectVisiblePosts()
        }
        return .handled
    }

    private func keyboardPost() -> BooruPost? {
        if let id = keyboardPostID,
           let index = model.index(ofPostID: id) {
            return model.posts[index]
        }
        if let leading = leadingVisiblePostID(), let index = model.index(ofPostID: leading) {
            keyboardPostID = leading
            return model.posts[index]
        }
        return model.posts.first
    }

    private func moveKeyboardCursor(by delta: Int) {
        let posts = model.posts
        guard !posts.isEmpty else { return }
        let current = keyboardPost().flatMap { post in
            model.index(ofPostID: post.globalID)
        } ?? 0
        let next = min(max(0, current + delta), posts.count - 1)
        let post = posts[next]
        keyboardPostID = post.globalID
        scrollRequest = post.globalID
        onVisiblePostChange?(post.globalID)
    }

    private func estimatedColumnCount() -> Int {
        let width = lastContentWidth > 0
            ? lastContentWidth
            : max(0, (horizontalSizeClass == .compact ? 390 : 900) - GalleryLayoutMetrics.gridPadding * 2)
        let preferred = GalleryThumbScale.preferredTileWidth(
            extent: activeExtent,
            tilingMode: tilingMode
        )
        let maxColumns = GalleryThumbScale.maxColumns(isCompact: isCompactWidth)
        return max(1, GalleryLayoutEngine.columnCount(
            for: width,
            preferredTileWidth: preferred,
            maxColumns: maxColumns
        ))
    }

    private func selectVisiblePosts() {
        let visibleIndices = visiblePostIDs.compactMap { model.index(ofPostID: $0) }.sorted()
        guard !visibleIndices.isEmpty else {
            if let post = keyboardPost() {
                SelectionStore.shared.select(post)
            }
            return
        }
        let posts = model.posts
        SelectionStore.shared.select(visibleIndices.map { posts[$0] })
    }
}

private struct PostThumbnailCell: View {
    let post: BooruPost
    var tileWidth: CGFloat?
    var upgradesToViewer = false
    let onTap: () -> Void
    let onLongPress: () -> Void
    let onSelectToggle: () -> Void

    @Environment(SelectionStore.self) private var selection
    @Environment(ServerStore.self) private var serverStore

    private var isSelected: Bool { selection.contains(post) }
    private var showsCheckbox: Bool { selection.showsCheckboxes }
    private var borderColor: Color? {
        guard serverStore.enabledCount >= 2 else { return nil }
        return serverStore.color(for: post.serverID)
    }

    var body: some View {
        Group {
            if let tileWidth {
                cellContent
                    .frame(width: tileWidth, alignment: .leading)
            } else {
                cellContent
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if SelectionInput.commandHeld {
                onSelectToggle()
            } else {
                onTap()
            }
        }
        .onLongPressGesture(minimumDuration: 0.45, perform: onLongPress)
    }

    private var cellContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressiveRemoteImage(
                previewURL: post.previewURL,
                viewerURL: post.viewerURL,
                upgradesToViewer: upgradesToViewer,
                contentMode: .fit
            )
            .aspectRatio(post.aspectRatio, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(
                        isSelected ? Color.accentColor : (borderColor ?? .clear),
                        lineWidth: isSelected ? 4 : (borderColor == nil ? 0 : 2)
                    )
            }
            .overlay(alignment: .topLeading) {
                if showsCheckbox {
                    SelectionCheckboxButton(isOn: isSelected, action: onSelectToggle)
                }
            }

            HStack {
                Text("#\(post.id)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(post.score)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Masonry columns are expensive (O(posts × columns)). Equatable skips recompute when
/// the post list identity and width bucket are unchanged — critical on wide Mac windows.
private struct ColumnsMasonryGallery: View, Equatable {
    let posts: [BooruPost]
    let postsRevision: Int
    let columnCount: Int
    let columnWidth: CGFloat
    var upgradesToViewer = false
    let onTap: (BooruPost) -> Void
    let onLongPress: (BooruPost) -> Void
    let onSelectToggle: (BooruPost) -> Void
    let onAppearPost: (BooruPost) -> Void
    let onDisappearPost: (BooruPost) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.postsRevision == rhs.postsRevision
            && lhs.posts.count == rhs.posts.count
            && lhs.posts.last?.globalID == rhs.posts.last?.globalID
            && lhs.upgradesToViewer == rhs.upgradesToViewer
            && lhs.columnCount == rhs.columnCount
            && lhs.columnWidth == rhs.columnWidth
    }

    var body: some View {
        let gridWidth = GalleryLayoutEngine.gridWidth(columnCount: columnCount, columnWidth: columnWidth)
        let columns = GalleryLayoutEngine.masonryColumns(
            posts: posts,
            columnCount: columnCount,
            columnWidth: columnWidth
        )

        HStack(alignment: .top, spacing: GalleryLayoutMetrics.spacing) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                LazyVStack(spacing: GalleryLayoutMetrics.spacing) {
                    ForEach(column) { item in
                        PostThumbnailCell(
                            post: item.post,
                            tileWidth: columnWidth,
                            upgradesToViewer: upgradesToViewer,
                            onTap: { onTap(item.post) },
                            onLongPress: { onLongPress(item.post) },
                            onSelectToggle: { onSelectToggle(item.post) }
                        )
                        .id(item.post.globalID)
                        .onAppear { onAppearPost(item.post) }
                        .onDisappear { onDisappearPost(item.post) }
                    }
                }
                .frame(width: columnWidth, alignment: .top)
            }
        }
        .frame(width: gridWidth, alignment: .topLeading)
    }
}

#Preview {
    @Previewable @State var column: NavigationSplitViewColumn = .detail

    PostResultsView(
        model: BrowseViewModel(site: BooruSiteFactory.previewSite),
        preferredCompactColumn: $column,
        tilingMode: .adaptive
    )
    .environment(GalleryCoordinator())
    .environment(PeekCoordinator())
    .environment(ServerStore.shared)
    .environment(AppSettingsStore.shared)
    .environment(SelectionStore.shared)
}
