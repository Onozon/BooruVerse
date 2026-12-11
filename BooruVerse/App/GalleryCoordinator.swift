import SwiftUI

@MainActor
@Observable
final class GalleryCoordinator {
    private(set) var model: BrowseViewModel?
    private(set) var posts: [BooruPost] = [] {
        didSet {
            postIndices = Dictionary(uniqueKeysWithValues: posts.enumerated().map { ($0.element.globalID, $0.offset) })
            postsRevision += 1
        }
    }
    private(set) var postsRevision = 0
    @ObservationIgnored private var postIndices: [String: Int] = [:]
    @ObservationIgnored private var relatedPosts: [BooruPost] = []
    @ObservationIgnored private var browsePostsRevision: Int?
    @ObservationIgnored private var browseRatingFilter: RatingFilter?
    /// Globally-unique post identity (`BooruPost.globalID`).
    private(set) var selectedPostID: String?
    /// Survives `dismiss()` so the grid can scroll to the last viewed post.
    private(set) var returnPostID: String?
    /// When false (random / peek family), pager posts are not replaced by the browse list.
    private(set) var followsBrowseList = true

    var isPresented: Bool {
        model != nil && selectedPostID != nil
    }

    func open(model: BrowseViewModel, postID: String) {
        guard model.index(ofPostID: postID) != nil else { return }
        present(model: model, posts: model.posts, selectedPostID: postID, followsBrowseList: true)
    }

    func open(
        model: BrowseViewModel,
        posts: [BooruPost],
        selectedPostID: String,
        followsBrowseList: Bool = false
    ) {
        guard posts.contains(where: { $0.globalID == selectedPostID }) else { return }
        present(model: model, posts: posts, selectedPostID: selectedPostID, followsBrowseList: followsBrowseList)
    }

    private func present(model: BrowseViewModel, posts: [BooruPost], selectedPostID: String, followsBrowseList: Bool) {
        self.model = model
        self.posts = posts
        self.selectedPostID = selectedPostID
        self.followsBrowseList = followsBrowseList
        relatedPosts.removeAll()
        browsePostsRevision = followsBrowseList ? model.postsRevision : nil
        browseRatingFilter = followsBrowseList ? AppSettingsStore.shared.ratingFilter : nil
        returnPostID = selectedPostID
    }

    func dismiss() {
        returnPostID = selectedPostID ?? returnPostID
        model = nil
        selectedPostID = nil
        posts = []
        relatedPosts.removeAll()
        browsePostsRevision = nil
        browseRatingFilter = nil
        followsBrowseList = true
    }

    func setSelectedPostID(_ postID: String) {
        guard postIndices[postID] != nil else { return }
        selectedPostID = postID
        returnPostID = postID
    }

    /// Jump to a related version, inserting it next to the current page when it is not in the pager.
    func selectRelated(_ post: BooruPost) {
        if postIndices[post.globalID] == nil {
            if followsBrowseList { relatedPosts.append(post) }
            if let selectedPostID, let index = postIndices[selectedPostID] {
                posts.insert(post, at: index + 1)
            } else {
                posts.append(post)
            }
        }
        selectedPostID = post.globalID
        returnPostID = post.globalID
    }

    func syncFromModel() {
        guard followsBrowseList, let model else { return }
        let revision = model.postsRevision
        let rating = AppSettingsStore.shared.ratingFilter
        guard browsePostsRevision != revision || browseRatingFilter != rating else { return }
        browsePostsRevision = revision
        browseRatingFilter = rating

        let base = model.posts
        posts = base + relatedPosts.filter { model.index(ofPostID: $0.globalID) == nil }
        if let selectedPostID, postIndices[selectedPostID] == nil {
            dismiss()
        }
    }

    func index(ofPostID postID: String) -> Int? {
        _ = postsRevision
        return postIndices[postID]
    }

    func isOpen(for model: BrowseViewModel) -> Bool {
        self.model === model
    }

    func consumeReturnPostID() -> String? {
        defer { returnPostID = nil }
        return returnPostID
    }
}
