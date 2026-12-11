import Foundation

/// Loads parent/child “other versions” for APIs that support `parent:<id>`.
@MainActor
@Observable
final class PostFamilyStore {
    static let shared = PostFamilyStore()

    private struct Key: Hashable {
        let serverID: String
        let rootID: Int

        init(_ post: BooruPost) {
            serverID = post.serverID
            rootID = post.familyRootID
        }
    }

    private let maxCachedFamilies = 64
    private var cache: [Key: [BooruPost]] = [:]
    @ObservationIgnored private var cachedOrder: [Key] = []
    @ObservationIgnored private var inFlight: Set<Key> = []

    func cachedFamily(for post: BooruPost) -> [BooruPost] {
        cache[Key(post)] ?? []
    }

    func loadIfNeeded(post: BooruPost) async {
        guard post.mayHaveFamily, let server = ServerStore.shared.server(host: post.serverID),
              server.flavor.supportsPostFamily else { return }
        let key = Key(post)
        guard cache[key] == nil, inFlight.insert(key).inserted else { return }
        defer { inFlight.remove(key) }

        let site = BooruSiteFactory.makeSite(for: server)
        let rootID = key.rootID

        do {
            var posts = try await site.fetchPosts(tags: "parent:\(rootID)", page: 1, limit: 100)
            if !posts.contains(where: { $0.id == rootID }),
               let root = try await site.fetchPost(id: rootID) {
                posts.insert(root, at: 0)
            }
            try Task.checkCancellation()
            let family = Self.sortedFamily(posts, rootID: rootID)
            if cachedOrder.count >= maxCachedFamilies {
                cache.removeValue(forKey: cachedOrder.removeFirst())
            }
            cachedOrder.append(key)
            cache[key] = family.count > 1 ? family : []
        } catch {
            // A later visit can retry transient failures.
        }
    }

    private static func sortedFamily(_ posts: [BooruPost], rootID: Int) -> [BooruPost] {
        var seen = Set<String>()
        let unique = posts.filter { seen.insert($0.globalID).inserted }
        return unique.sorted { lhs, rhs in
            let lhsIsRoot = lhs.id == rootID
            let rhsIsRoot = rhs.id == rootID
            if lhsIsRoot != rhsIsRoot { return lhsIsRoot }
            return lhs.id < rhs.id
        }
    }
}
