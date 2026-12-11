import Foundation

enum PostListMode: Sendable {
    case browse
    case favorites
    case pool
    case popular
}

@MainActor
@Observable
final class BrowseViewModel {
    static let pageSize = 40
    static let perServerLimit = 40

    /// Backends this view model aggregates. One element for pool/single-server modes, many for browse.
    let servers: [any BooruSite & BooruBrowsing]
    let mode: PostListMode

    /// Pool identifier when `mode == .pool`.
    let poolID: Int?

    /// Selected period when `mode == .popular` and channel is a popular window.
    private(set) var popularPeriod: PopularPeriod = .day
    /// Feed capsule selection (Personal / Day / Week / Month). Used when `mode == .popular`.
    private(set) var feedChannel: FeedChannel = .day

    var tagQuery = TagQuery()
    /// Everything fetched from the servers, before the rating filter is applied.
    @ObservationIgnored private var allPosts: [BooruPost] = []
    @ObservationIgnored private var visiblePosts: VisiblePosts?
    private(set) var postsRevision = 0

    private struct VisiblePosts {
        let revision: Int
        let filter: RatingFilter
        let posts: [BooruPost]
        let indices: [String: Int]
    }

    /// Posts actually shown, honoring the global rating filter.
    var posts: [BooruPost] { visiblePostSnapshot().posts }

    func index(ofPostID id: String) -> Int? {
        visiblePostSnapshot().indices[id]
    }

    private func visiblePostSnapshot() -> VisiblePosts {
        let revision = postsRevision
        let filter = AppSettingsStore.shared.ratingFilter
        if let visiblePosts, visiblePosts.revision == revision, visiblePosts.filter == filter {
            return visiblePosts
        }

        let posts = filter == .all ? allPosts : allPosts.filter { filter.allows($0.rating) }
        var indices: [String: Int] = [:]
        indices.reserveCapacity(posts.count)
        for (index, post) in posts.enumerated() {
            indices[post.globalID] = index
        }
        let snapshot = VisiblePosts(revision: revision, filter: filter, posts: posts, indices: indices)
        visiblePosts = snapshot
        return snapshot
    }
    /// Tag sidebar state — separate observable so resolve/refresh does not redraw the grid.
    @ObservationIgnored
    let tagChrome = PageTagChrome()

    var suggestions: [BooruTag] = []
    var inputFragment = ""

    private(set) var visiblePage = 1
    private(set) var loadedThroughPage = 0
    private(set) var hasMorePages = true
    private(set) var isLoadingMore = false
    private(set) var needsMorePostsAction = false

    var isLoading = false
    var isSearchingSuggestions = false
    var errorMessage: String?
    var isLoadingRandom = false
    var randomLoadError: String?

    private var postsLoadGeneration = 0
    @ObservationIgnored private var postsLoadTask: Task<Void, Never>?
    private(set) var listGeneration = 0

    // Compatibility shims for call sites that still read tag chrome via the VM.
    var pageTags: [BooruTag] {
        get { tagChrome.pageTags }
        set { tagChrome.replacePageTags(newValue) }
    }
    var pageTagGroups: [BooruTagGroup] { tagChrome.pageTagGroups }
    var tagIndexRevision: Int { tagChrome.tagIndexRevision }
    var pageTagsRevision: Int { tagChrome.pageTagsRevision }
    var isResolvingPageTagColors: Bool { tagChrome.isResolvingPageTagColors }

    private var hasBootstrapped = false
    private var loadedPostIDs: Set<String> = []

    /// Browse pagination fan-out.
    private var browseAggregator: PostFeedAggregator?
    /// Personal feed: one multi-server cursor per selected tag set.
    private var personalAggregator: PersonalFeedAggregator?
    /// Interleaved (server, native id) favorite targets for favorites mode.
    private var favoritePairs: [(server: any BooruSite & BooruBrowsing, id: Int)] = []

    private var suggestionTask: Task<Void, Never>?
    private var pageTagsResolveTask: Task<Void, Never>?
    private var pageTagsRefreshTask: Task<Void, Never>?

    /// Tag name -> occurrence count for the current page. Cached so incremental type-resolution
    /// refreshes only re-look-up colors instead of re-scanning every post on the page.
    private var pageTagCounts: [(name: String, count: Int)] = []
    /// Timestamp of the last applied page-tag refresh, used to throttle rebuilds during resolution.
    private var lastPageTagsRefresh: Date = .distantPast

    var displayName: String {
        switch servers.count {
        case 0: "No Servers"
        case 1: servers[0].displayName
        default: "All Servers"
        }
    }

    init(servers: [any BooruSite & BooruBrowsing], mode: PostListMode = .browse, poolID: Int? = nil) {
        self.servers = servers
        self.mode = mode
        self.poolID = poolID
    }

    convenience init(site: any BooruSite & BooruBrowsing, mode: PostListMode = .browse, poolID: Int? = nil) {
        self.init(servers: [site], mode: mode, poolID: poolID)
    }

    private func loadTagCache() async {
        await withTaskGroup(of: Void.self) { group in
            for server in servers {
                let siteID = server.siteID
                group.addTask {
                    await TagIndexStore.shared.loadCache(siteID: siteID)
                }
            }
        }
        guard !Task.isCancelled else { return }
        tagChrome.bumpTagIndexRevision()
    }

    /// Loads the first page if this model has never finished a load.
    /// Safe to call from `.task` on tab switches: a cancelled first load does not stick
    /// forever (iPad `TabView` tears down Browse while the request is in flight).
    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        await loadTagCache()
        guard !Task.isCancelled, !hasBootstrapped else { return }

        switch mode {
        case .browse, .pool, .popular:
            await loadPosts(resetPage: true)
        case .favorites:
            await loadFavorites()
        }
        if !Task.isCancelled {
            hasBootstrapped = true
        }
    }

    /// Picks a random enabled backend on-device, then asks that site for one random post.
    func fetchRandomPost() async -> BooruPost? {
        randomLoadError = nil
        let candidates = servers.filter { $0.apiFlavor.supportsRandomPosts }.shuffled()
        guard !candidates.isEmpty else {
            randomLoadError = "No servers available."
            return nil
        }

        isLoadingRandom = true
        defer { isLoadingRandom = false }

        let filter = AppSettingsStore.shared.ratingFilter
        var lastError: String?
        for server in candidates {
            let tags = Self.query(server.apiFlavor.randomPostTag, withRating: filter, flavor: server.apiFlavor)
            do {
                let posts = try await server.fetchPosts(tags: tags, page: 1, limit: 1)
                if let post = posts.first, filter.allows(post.rating) {
                    return post
                }
                lastError = "Empty result from \(server.displayName)."
            } catch {
                lastError = error.localizedDescription
            }
        }

        randomLoadError = lastError ?? "Couldn't load a random post."
        return nil
    }

    func site(forHost host: String) -> (any BooruSite & BooruBrowsing)? {
        servers.first { $0.siteID == host }
    }

    func postTagGroups(for post: BooruPost) -> [BooruTagGroup] {
        _ = tagChrome.tagIndexRevision
        let tags = post.tags.map { name in
            BooruTag(
                name: name,
                postCount: 1,
                type: TagIndexStore.shared.type(for: name, siteID: post.serverID) ?? tagType(for: name)
            )
        }
        return tags.groupedByType
    }

    func resolvePostTags(for post: BooruPost) {
        let server = servers.first { $0.siteID == post.serverID }
        resolveTagNames(post.tags, on: server)
    }

    func resolveTagNames(_ names: [String]) {
        for server in servers {
            resolveTagNames(names, on: server)
        }
    }

    private func resolveTagNames(_ names: [String], on server: (any BooruSite & BooruBrowsing)?) {
        guard let server, !names.isEmpty else { return }
        Task {
            await TagIndexStore.shared.resolveMissing(
                names: names,
                site: server,
                siteID: server.siteID
            ) {
                self.tagChrome.bumpTagIndexRevision()
            }
        }
    }

    /// Best-known type for a tag across all enabled servers, preferring a specific (non-general) type.
    func tagType(for name: String) -> BooruTagType {
        _ = tagChrome.tagIndexRevision
        for server in servers {
            if let type = TagIndexStore.shared.type(for: name, siteID: server.siteID), type != .general {
                return type
            }
        }
        for server in servers {
            if let type = TagIndexStore.shared.type(for: name, siteID: server.siteID) {
                return type
            }
        }
        return .general
    }

    func isFavorite(_ post: BooruPost) -> Bool {
        _ = FavoritePostStore.shared.revision
        return FavoritePostStore.shared.isFavorite(postID: post.id, siteID: post.serverID)
    }

    func toggleFavorite(_ post: BooruPost) {
        FavoritePostStore.shared.toggleOrRequestAdd(post)
        // Folder picker path refreshes Favorites after confirm via store.revision observers.
        if mode == .favorites, !FavoritePostStore.shared.isPresentingFolderPicker {
            Task { await refreshPosts() }
        }
    }

    func requestMoveFavorite(_ post: BooruPost) {
        FavoritePostStore.shared.requestAdd(
            posts: [FavoriteEntry(post: post, folderID: FavoritePostStore.shared.lastFolderID)],
            allowMove: true
        )
    }

    func pageNumber(forPostAt index: Int) -> Int {
        guard index >= 0 else { return 1 }
        return index / Self.pageSize + 1
    }

    func setVisiblePage(_ page: Int) {
        guard page > 0, page != visiblePage else { return }
        visiblePage = page
        updatePageTagsForVisiblePage()
    }

    func loadMorePosts() async {
        guard hasMorePages, !isLoading, !isLoadingMore else { return }
        await loadPageBatch(isInitial: false)
    }

    func setPopularPeriod(_ period: PopularPeriod) async {
        await setFeedChannel(FeedChannel(period: period))
    }

    /// Sets channel without reloading (used when restoring a persisted session).
    func applyFeedChannel(_ channel: FeedChannel) {
        feedChannel = channel
        if let period = channel.popularPeriod {
            popularPeriod = period
        }
    }

    func setFeedChannel(_ channel: FeedChannel) async {
        guard mode == .popular, channel != feedChannel else { return }
        applyFeedChannel(channel)
        await resetAndLoadFirstPage()
    }

    /// Reload Personal when the selected tag sets change.
    func reloadPersonalFeedIfNeeded() async {
        guard mode == .popular, feedChannel == .personal else { return }
        await resetAndLoadFirstPage()
    }

    func loadMorePostsIfNeeded(nearPostID globalID: String) async {
        guard let index = index(ofPostID: globalID) else { return }
        guard index >= posts.count - 8 else { return }
        await loadMorePosts()
    }

    func loadFavorites() async {
        guard mode == .favorites else { return }
        rebuildFavoritePairs()
        await resetAndLoadFirstPage()
    }

    func savePostToPhotos(_ post: BooruPost) async throws {
        try await PostImageSaver.saveToPhotos(post: post)
    }

    func exportDocument(for post: BooruPost) async throws -> SavedImageDocument {
        let data = try await PostImageSaver.imageData(for: post)
        return SavedImageDocument(data: data)
    }

    func refreshPosts() async {
        if mode == .favorites {
            rebuildFavoritePairs()
            await resetAndLoadFirstPage()
        } else {
            await loadPosts(resetPage: true)
        }
    }

    func loadPosts(resetPage: Bool = false) async {
        if mode == .favorites {
            if resetPage {
                rebuildFavoritePairs()
                await resetAndLoadFirstPage()
            } else {
                await loadMorePosts()
            }
            return
        }

        if resetPage {
            await resetAndLoadFirstPage()
        } else {
            await loadMorePosts()
        }
    }

    private func resetAndLoadFirstPage() async {
        guard !Task.isCancelled else { return }
        postsLoadTask?.cancel()
        postsLoadGeneration += 1
        listGeneration += 1
        isLoading = false
        isLoadingMore = false
        loadedThroughPage = 0
        hasMorePages = true
        visiblePage = 1
        allPosts = []
        visiblePosts = nil
        postsRevision += 1
        loadedPostIDs = []
        pageTagsResolveTask?.cancel()
        pageTagsRefreshTask?.cancel()
        updatePageTagsForVisiblePage()

        if mode == .browse {
            browseAggregator = PostFeedAggregator(clients: servers, perServerLimit: Self.perServerLimit)
        }
        personalAggregator = mode == .popular && feedChannel == .personal
            ? PersonalFeedAggregator(
                tagSets: PersonalFeedStore.shared.personalSets.map(\.tags),
                clients: servers,
                perServerLimit: Self.perServerLimit
            )
            : nil
        await loadPageBatch(isInitial: true)
    }

    private func loadPageBatch(isInitial: Bool) async {
        guard !Task.isCancelled else { return }
        let generation = postsLoadGeneration
        let initialCount = posts.count
        errorMessage = nil
        needsMorePostsAction = false
        setLoading(isInitial: isInitial, true)

        let task = Task {
            defer {
                if generation == postsLoadGeneration {
                    postsLoadTask = nil
                    setLoading(isInitial: isInitial, false)
                    if !Task.isCancelled {
                        needsMorePostsAction = hasMorePages && posts.count == initialCount && loadedThroughPage > 0
                        if isInitial { updatePageTagsForVisiblePage() }
                    }
                }
            }
            // A page can contain only filtered posts or IDs already seen in the feed.
            for _ in 0..<9 {
                let previousPage = loadedThroughPage
                await fetchNextPage(generation: generation)
                guard !Task.isCancelled, generation == postsLoadGeneration, hasMorePages,
                      loadedThroughPage > previousPage, posts.count == initialCount else { return }
            }
        }
        postsLoadTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func fetchNextPage(generation: Int) async {
        guard !Task.isCancelled else { return }
        do {
            switch mode {
            case .browse:
                try await fetchBrowsePage(generation: generation)
            case .favorites:
                await fetchFavoritesPage(generation: generation)
            case .pool:
                try await fetchPoolPage(generation: generation)
            case .popular:
                if feedChannel == .personal {
                    try await fetchPersonalPage(generation: generation)
                } else {
                    try await fetchPopularPage(generation: generation)
                }
            }
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled, generation == postsLoadGeneration else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func fetchBrowsePage(generation: Int) async throws {
        guard let aggregator = browseAggregator else { return }
        guard aggregator.hasMore else {
            hasMorePages = false
            return
        }

        let query = tagQuery.searchString
        let ratingFilter = AppSettingsStore.shared.ratingFilter
        let fetched = try await aggregator.loadNextPage { client, page, limit in
            let tags = Self.query(query, withRating: ratingFilter, flavor: client.apiFlavor)
            return try await client.fetchPosts(tags: tags, page: page, limit: limit)
        }
        guard !Task.isCancelled, generation == postsLoadGeneration else { return }
        appendPosts(fetched)
        loadedThroughPage += 1
        hasMorePages = aggregator.hasMore
    }

    private func fetchPoolPage(generation: Int) async throws {
        guard hasMorePages, let poolID, let poolSite = servers.first as? BooruPools else {
            hasMorePages = false
            return
        }

        let pageToLoad = loadedThroughPage + 1
        let fetched = try await poolSite.fetchPoolPosts(poolID: poolID, page: pageToLoad, limit: Self.pageSize)
        guard !Task.isCancelled, generation == postsLoadGeneration else { return }
        appendPosts(fetched)
        loadedThroughPage = pageToLoad
        hasMorePages = !fetched.isEmpty
    }

    private func fetchPopularPage(generation: Int) async throws {
        let popularServers = servers.compactMap { $0 as? BooruPopular }
        guard !popularServers.isEmpty else {
            hasMorePages = false
            return
        }

        let period = popularPeriod
        var byServer: [Int: [BooruPost]] = [:]
        try await withThrowingTaskGroup(of: (Int, [BooruPost]?).self) { group in
            for (index, server) in popularServers.enumerated() {
                group.addTask {
                    do {
                        return (index, try await server.fetchPopular(period: period))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let urlError as URLError where urlError.code == .cancelled {
                        throw CancellationError()
                    } catch {
                        return (index, nil)
                    }
                }
            }
            for try await (index, posts) in group {
                byServer[index] = posts
            }
        }
        guard !Task.isCancelled, generation == postsLoadGeneration else { return }
        guard !byServer.isEmpty else { throw PostFeedAggregatorError.allServersFailed }

        let merged = Self.interleave(byServer, order: Array(popularServers.indices))
        appendPosts(merged)
        loadedThroughPage = 1
        hasMorePages = false
    }

    private func fetchPersonalPage(generation: Int) async throws {
        guard let aggregator = personalAggregator, aggregator.hasMore else {
            hasMorePages = false
            return
        }

        let ratingFilter = AppSettingsStore.shared.ratingFilter
        let fetched = try await aggregator.loadNextPage(ratingFilter: ratingFilter) { base, filter, flavor in
            Self.query(base, withRating: filter, flavor: flavor)
        }
        guard !Task.isCancelled, generation == postsLoadGeneration else { return }
        appendPosts(fetched, mergeByDate: true)
        loadedThroughPage += 1
        hasMorePages = aggregator.hasMore
    }

    private func fetchFavoritesPage(generation: Int) async {
        guard hasMorePages else { return }

        let pageToLoad = loadedThroughPage + 1
        let start = (pageToLoad - 1) * Self.pageSize
        guard start < favoritePairs.count else {
            hasMorePages = false
            return
        }

        let slice = Array(favoritePairs[start..<min(start + Self.pageSize, favoritePairs.count)])
        let fetched = await withTaskGroup(of: (Int, BooruPost?).self) { group in
            var pending = slice.enumerated().makeIterator()
            var ordered = [BooruPost?](repeating: nil, count: slice.count)

            func enqueueNext() {
                guard let (index, target) = pending.next() else { return }
                _ = group.addTaskUnlessCancelled {
                    (index, try? await target.server.fetchPost(id: target.id))
                }
            }

            for _ in 0..<min(6, slice.count) {
                enqueueNext()
            }
            while let (index, post) = await group.next() {
                ordered[index] = post
                enqueueNext()
            }
            return ordered.compactMap { $0 }
        }

        guard !Task.isCancelled, generation == postsLoadGeneration else { return }
        appendPosts(fetched)
        FavoritePostStore.shared.backfillPreviews(from: fetched)
        loadedThroughPage = pageToLoad
        hasMorePages = start + Self.pageSize < favoritePairs.count
    }

    private func rebuildFavoritePairs() {
        let folderID = FavoritePostStore.shared.activeFolderID
        let perServer = servers.map { server in
            (server, FavoritePostStore.shared.favoriteIDs(for: server.siteID, folderID: folderID))
        }
        var pairs: [(server: any BooruSite & BooruBrowsing, id: Int)] = []
        var row = 0
        var added = true
        while added {
            added = false
            for (server, ids) in perServer where row < ids.count {
                pairs.append((server, ids[row]))
                added = true
            }
            row += 1
        }
        favoritePairs = pairs
    }

    private func appendPosts(_ fetched: [BooruPost], mergeByDate: Bool = false) {
        let unique = fetched.filter { loadedPostIDs.insert($0.globalID).inserted }
        guard !unique.isEmpty else { return }

        // Release the previous snapshot before mutating the backing array.
        visiblePosts = nil
        if mergeByDate, let oldest = allPosts.last, let newest = unique.first,
           PersonalFeedAggregator.recencySort(newest, oldest) {
            allPosts = PersonalFeedAggregator.mergeByRecency(allPosts, unique)
        } else {
            allPosts.append(contentsOf: unique)
        }
        postsRevision += 1
    }

    private func setLoading(isInitial: Bool, _ isOn: Bool) {
        if isInitial {
            isLoading = isOn
        } else {
            isLoadingMore = isOn
        }
    }

    /// Appends the flavor-specific rating constraint to a browse query. Server-side filtering is a
    /// bandwidth optimization; `posts` still applies the same filter client-side as a safety net.
    nonisolated static func query(_ base: String, withRating filter: RatingFilter, flavor: BooruAPIFlavor) -> String {
        guard let ratingTag = ratingTag(for: filter, flavor: flavor) else { return base }
        return base.isEmpty ? ratingTag : "\(base) \(ratingTag)"
    }

    nonisolated private static func ratingTag(for filter: RatingFilter, flavor: BooruAPIFlavor) -> String? {
        switch filter {
        case .all:
            return nil
        case .hideExplicit:
            switch flavor {
            case .moebooru: return "-rating:e"          // Moebooru honors only one rating tag.
            case .gelbooru: return "-rating:explicit"
            case .danbooru2: return "rating:g,s,q"      // comma-OR keeps it to a single tag.
            }
        case .safeOnly:
            switch flavor {
            case .moebooru: return "rating:s"           // positive form (double-negation is ignored).
            case .gelbooru: return "-rating:questionable -rating:explicit"
            case .danbooru2: return "rating:g"          // exclude Danbooru sensitive (`s`).
            }
        }
    }

    /// Reload when the global rating filter changes (server query + client filter must stay in sync).
    func applyRatingFilterChange() async {
        await loadPosts(resetPage: true)
    }

    private static func interleave(_ groups: [Int: [BooruPost]], order: [Int]) -> [BooruPost] {
        var result: [BooruPost] = []
        var seen = Set<String>()
        var row = 0
        var added = true
        while added {
            added = false
            for index in order {
                guard let posts = groups[index], row < posts.count else { continue }
                added = true
                let post = posts[row]
                if seen.insert(post.globalID).inserted {
                    result.append(post)
                }
            }
            row += 1
        }
        return result
    }

    func addTag(_ tag: String) async {
        guard mode == .browse else { return }
        tagQuery.add(tag)
        inputFragment = ""
        suggestions = []
        await loadPosts(resetPage: true)
    }

    /// Toggle a Browse search tag without leaving the current overlay/tab.
    func toggleTag(_ tag: String) async {
        guard mode == .browse else { return }
        let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        if tagQuery.contains(normalized) {
            tagQuery.remove(normalized)
        } else {
            tagQuery.add(normalized)
        }
        inputFragment = ""
        suggestions = []
        await loadPosts(resetPage: true)
    }

    func hasTag(_ tag: String) -> Bool {
        tagQuery.contains(tag)
    }

    func removeTag(_ tag: String) async {
        guard mode == .browse else { return }
        tagQuery.remove(tag)
        await loadPosts(resetPage: true)
    }

    func clearTags() async {
        guard mode == .browse else { return }
        tagQuery.clear()
        inputFragment = ""
        suggestions = []
        await loadPosts(resetPage: true)
    }

    var savedTagSets: [SavedTagSet] {
        _ = SavedTagSetStore.shared.revision
        return SavedTagSetStore.shared.sets
    }

    func saveCurrentTagSet(named name: String, addToPersonal: Bool = false) {
        guard !tagQuery.tags.isEmpty else { return }
        SavedTagSetStore.shared.save(name: name, tags: tagQuery.tags, addToPersonal: addToPersonal)
        AppDebug.log(
            "SavedTagSets",
            "save requested name=\(name) tags=\(tagQuery.tags.count) personal=\(addToPersonal)"
        )
    }

    func applySavedTagSet(_ set: SavedTagSet) async {
        guard mode == .browse else { return }
        tagQuery.tags = set.tags
        inputFragment = ""
        suggestions = []
        await loadPosts(resetPage: true)
    }

    func deleteSavedTagSet(_ set: SavedTagSet) {
        SavedTagSetStore.shared.delete(set)
    }

    func onInputChanged(_ value: String) {
        suggestionTask?.cancel()

        let fragment = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard fragment.count >= 2 else {
            suggestions = []
            return
        }

        suggestionTask = Task {
            isSearchingSuggestions = true
            defer { isSearchingSuggestions = false }

            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }

            let merged = await suggestFromAllServers(fragment: fragment)
            guard !Task.isCancelled else { return }
            suggestions = merged
        }
    }

    private func suggestFromAllServers(fragment: String) async -> [BooruTag] {
        let current = tagQuery.tags
        let lists = await withTaskGroup(of: [BooruTag].self) { group -> [[BooruTag]] in
            for server in servers {
                group.addTask {
                    (try? await server.suggestTags(currentTags: current, fragment: fragment, limit: 24)) ?? []
                }
            }
            return await group.reduce(into: [[BooruTag]]()) { $0.append($1) }
        }

        var byName: [String: BooruTag] = [:]
        for list in lists {
            for tag in list where !tag.name.isEmpty {
                if let existing = byName[tag.name] {
                    byName[tag.name] = BooruTag(
                        name: tag.name,
                        postCount: existing.postCount + tag.postCount,
                        type: existing.type != .general ? existing.type : tag.type
                    )
                } else {
                    byName[tag.name] = tag
                }
            }
        }

        let results = byName.values
            .filter { !current.contains($0.name) }
            .sorted { $0.postCount > $1.postCount }
        return Array(results.prefix(24))
    }

    func commitInput() async {
        let fragment = inputFragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fragment.isEmpty else { return }
        await addTag(fragment)
    }

    /// Cheap rebuild used by incremental resolution: re-colors the cached page tags from the
    /// latest resolved types without re-scanning the page's posts.
    private func refreshPageTagTypes() {
        guard !pageTagCounts.isEmpty else { return }
        applyPageTags(from: pageTagCounts)
    }

    private func updatePageTagsForVisiblePage() {
        let posts = self.posts
        let start = (visiblePage - 1) * Self.pageSize
        guard start < posts.count else {
            if posts.isEmpty {
                updatePageTags(from: [])
                pageTagsResolveTask?.cancel()
                tagChrome.setResolving(false)
            }
            return
        }
        let end = min(start + Self.pageSize, posts.count)
        let slice = Array(posts[start..<end])
        updatePageTags(from: slice)
        resolvePageTagTypes(forPage: visiblePage, loadGeneration: postsLoadGeneration)
    }

    private func updatePageTags(from posts: [BooruPost]) {
        var counts: [String: Int] = [:]
        for post in posts {
            for tag in post.tags where !tag.isEmpty {
                counts[tag, default: 0] += 1
            }
        }
        pageTagCounts = counts.map { (name: $0.key, count: $0.value) }
        applyPageTags(from: pageTagCounts)
    }

    /// Builds `pageTags` from cached counts + current tag types, skipping the re-render when nothing
    /// visible changed (e.g. a resolver batch didn't touch any tag on this page).
    private func applyPageTags(from counts: [(name: String, count: Int)]) {
        let newTags = counts.map { entry in
            BooruTag(name: entry.name, postCount: entry.count, type: tagType(for: entry.name))
        }
        tagChrome.replacePageTags(newTags)
    }

    /// Throttles the many incremental "types resolved" callbacks into at most one rebuild per
    /// `minInterval`, so the tag list re-lays-out a couple of times for a whole page instead of once
    /// per resolved chunk. Spaced-out callbacks (slow network) can't each trigger a relayout, and
    /// bursts collapse into a single trailing rebuild — both of which caused the scroll stutter.
    private func schedulePageTagsRefresh(forPage expectedPage: Int, loadGeneration: Int) {
        pageTagsRefreshTask?.cancel()
        let minInterval: TimeInterval = 0.6
        let elapsed = Date().timeIntervalSince(lastPageTagsRefresh)
        let delay = max(0, minInterval - elapsed)
        pageTagsRefreshTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, !Task.isCancelled,
                  self.visiblePage == expectedPage,
                  loadGeneration == self.postsLoadGeneration else { return }
            self.lastPageTagsRefresh = Date()
            self.tagChrome.bumpTagIndexRevision()
            self.refreshPageTagTypes()
        }
    }

    /// Fetches types for tags on the current page that are unknown on any enabled server.
    private func resolvePageTagTypes(forPage expectedPage: Int, loadGeneration: Int) {
        pageTagsResolveTask?.cancel()

        let names = tagChrome.pageTags.map(\.name)
        guard !names.isEmpty else {
            tagChrome.setResolving(false)
            return
        }

        let hasMissing = names.contains { name in
            servers.contains { TagIndexStore.shared.type(for: name, siteID: $0.siteID) == nil }
        }
        guard hasMissing else {
            tagChrome.setResolving(false)
            return
        }

        tagChrome.setResolving(true)
        pageTagsResolveTask = Task {
            defer {
                if !Task.isCancelled, visiblePage == expectedPage, loadGeneration == postsLoadGeneration {
                    tagChrome.setResolving(false)
                }
            }

            await withTaskGroup(of: Void.self) { group in
                for server in servers {
                    group.addTask {
                        await TagIndexStore.shared.resolveMissing(
                            names: names,
                            site: server,
                            siteID: server.siteID
                        ) {
                            guard self.visiblePage == expectedPage,
                                  loadGeneration == self.postsLoadGeneration else { return }
                            self.schedulePageTagsRefresh(forPage: expectedPage, loadGeneration: loadGeneration)
                        }
                    }
                }
            }

            guard !Task.isCancelled,
                  visiblePage == expectedPage,
                  loadGeneration == postsLoadGeneration else { return }
            // Final authoritative refresh once every server finished resolving.
            pageTagsRefreshTask?.cancel()
            lastPageTagsRefresh = Date()
            tagChrome.bumpTagIndexRevision()
            refreshPageTagTypes()
        }
    }
}
