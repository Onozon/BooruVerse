import SwiftUI

@MainActor
@Observable
final class PeekCoordinator {
    private(set) var model: BrowseViewModel?
    private var postID: String?

    var isPresented: Bool {
        activePost != nil
    }

    func open(model: BrowseViewModel, postID: String) {
        guard model.index(ofPostID: postID) != nil else { return }
        self.model = model
        self.postID = postID
    }

    func dismiss() {
        model = nil
        postID = nil
    }

    func isOpen(for model: BrowseViewModel) -> Bool {
        self.model === model
    }

    var activePost: BooruPost? {
        guard let model, let postID, let index = model.index(ofPostID: postID) else { return nil }
        return model.posts[index]
    }
}
