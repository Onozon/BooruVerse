import Foundation
import XCTest
@testable import BooruVerse

final class FilteredFeedPerformanceTests: XCTestCase {
    @MainActor
    func testLookupsInLoadedFilteredFeed() async {
        let settings = AppSettingsStore.shared
        let previousFilter = settings.ratingFilter
        settings.ratingFilter = .safeOnly
        defer { settings.ratingFilter = previousFilter }

        let site = PerformanceBrowseSite()
        let model = BrowseViewModel(site: site)
        await model.loadPosts(resetPage: true)
        for _ in 1..<site.pageCount {
            await model.loadMorePosts()
        }

        let posts = model.posts
        let expectedCount = site.pageCount * BrowseViewModel.perServerLimit / 2
        XCTAssertEqual(posts.count, expectedCount)
        guard posts.count == expectedCount else { return }

        // Exercise the gallery's real lookup without requesting a new page.
        let ids = posts.dropLast(8).suffix(250).map(\.globalID)
        for id in ids {
            await model.loadMorePostsIfNeeded(nearPostID: id)
        }

        let clock = ContinuousClock()
        let roundsPerSample = 4
        var samples: [Double] = []
        for _ in 0..<7 {
            let start = clock.now
            for _ in 0..<roundsPerSample {
                for id in ids {
                    await model.loadMorePostsIfNeeded(nearPostID: id)
                }
            }
            let elapsed = start.duration(to: clock.now).components
            samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
        }

        XCTAssertEqual(model.loadedThroughPage, site.pageCount)
        let median = samples.sorted()[samples.count / 2]
        let formatted = samples.map { String(format: "%.3f", $0) }.joined(separator: ",")
        print("BOORUVERSE_BENCHMARK feed_lookup visible_posts=\(posts.count) calls=\(ids.count * roundsPerSample) median_ms=\(String(format: "%.3f", median)) samples_ms=\(formatted)")
    }
}

nonisolated private struct PerformanceBrowseSite: BooruSite, BooruBrowsing {
    let pageCount = 200
    let siteID = "benchmark.example"
    var displayName: String { siteID }
    var baseURL: URL { URL(string: "https://benchmark.example")! }
    var apiFlavor: BooruAPIFlavor { .moebooru }

    func fetchPosts(tags: String, page: Int, limit: Int) async throws -> [BooruPost] {
        guard page <= pageCount else { return [] }
        let firstID = (page - 1) * limit
        return (firstID..<(firstID + limit)).map { id in
            BooruPost(
                serverID: siteID,
                id: id,
                md5: "",
                tags: [],
                rating: id.isMultiple(of: 2) ? .safe : .explicit,
                score: 0,
                width: 100,
                height: 100,
                previewURL: nil,
                sampleURL: nil,
                fileURL: nil,
                fileExt: "jpg",
                sourceURL: nil,
                createdAt: nil,
                parentID: nil,
                hasChildren: false
            )
        }
    }

    func suggestTags(currentTags: [String], fragment: String, limit: Int) async throws -> [BooruTag] { [] }

    func fetchTagIndexPage(page: Int, limit: Int) async throws -> [BooruTag] { [] }

    func fetchTagTypes(for names: [String], onBatch: (@MainActor () -> Void)?) async -> [BooruTag] { [] }
}
