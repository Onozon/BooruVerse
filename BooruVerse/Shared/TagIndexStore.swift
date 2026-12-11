import Foundation

@MainActor
@Observable
final class TagIndexStore {
    static let shared = TagIndexStore()

    private(set) var cachedCounts: [String: Int] = [:]
    private(set) var revision = 0

    @ObservationIgnored private var typesBySite: [String: [String: BooruTagType]] = [:]
    @ObservationIgnored private var loadedSites: Set<String> = []
    @ObservationIgnored private var pendingReads: [String: Task<[String: BooruTagType], Never>] = [:]
    @ObservationIgnored private var pendingWrites: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var dirtySites: Set<String> = []
    @ObservationIgnored private var backoffBySite: [String: MissingTags] = [:]
    private let disk = TagIndexDisk()

    private struct MissingTags {
        let retryAt: Date
        var names: Set<String> = []
    }

    private init() {}

    func cachedCount(for siteID: String) -> Int {
        cachedCounts[siteID] ?? typesBySite[siteID]?.count ?? 0
    }

    func type(for name: String, siteID: String) -> BooruTagType? {
        _ = revision
        return typesBySite[siteID]?[name]
    }

    func loadCache(siteID: String) async {
        guard !loadedSites.contains(siteID) else { return }
        let task = pendingReads[siteID] ?? Task { await disk.load(siteID: siteID) }
        pendingReads[siteID] = task
        let tags = await task.value
        guard loadedSites.insert(siteID).inserted else { return }
        pendingReads[siteID] = nil
        guard !tags.isEmpty else { return }

        // Preserve tags returned by the network while the cache was loading.
        typesBySite[siteID, default: [:]].merge(tags) { current, _ in current }
        cachedCounts[siteID] = typesBySite[siteID]?.count
        revision += 1
    }

    func merge(_ tags: [BooruTag], siteID: String) {
        var changed = false
        for tag in tags where !tag.name.isEmpty {
            guard typesBySite[siteID]?[tag.name] != tag.type else { continue }
            typesBySite[siteID, default: [:]][tag.name] = tag.type
            changed = true
        }
        guard changed else { return }
        cachedCounts[siteID] = typesBySite[siteID]?.count
        revision += 1
        scheduleSave(siteID: siteID)
    }

    func resolveMissing(
        names: [String],
        site: any BooruSite & BooruBrowsing,
        siteID: String,
        onUpdate: (@MainActor () -> Void)? = nil
    ) async {
        let now = Date()
        if let backoff = backoffBySite[siteID], backoff.retryAt <= now {
            backoffBySite[siteID] = nil
        }
        let recentMisses = backoffBySite[siteID]?.names ?? []
        let missing = Set(names).filter { name in
            !name.isEmpty && typesBySite[siteID]?[name] == nil && !recentMisses.contains(name)
        }
        guard !missing.isEmpty else { return }

        let fetched = await site.fetchTagTypes(for: Array(missing), onBatch: onUpdate)
        merge(fetched, siteID: siteID)
        guard !Task.isCancelled else { return }
        onUpdate?()

        let stillMissing = missing.filter { typesBySite[siteID]?[$0] == nil }
        if !stillMissing.isEmpty {
            // An empty result can also mean a temporary network error.
            let now = Date()
            if (backoffBySite[siteID]?.retryAt ?? .distantPast) <= now {
                backoffBySite[siteID] = MissingTags(retryAt: now.addingTimeInterval(30))
            }
            backoffBySite[siteID]?.names.formUnion(stillMissing)
        }
    }

    private func scheduleSave(siteID: String) {
        dirtySites.insert(siteID)
        guard pendingWrites[siteID] == nil else { return }
        pendingWrites[siteID] = Task {
            await loadCache(siteID: siteID)
            while dirtySites.contains(siteID) {
                try? await Task.sleep(for: .milliseconds(500))
                dirtySites.remove(siteID)
                if let tags = typesBySite[siteID] {
                    await disk.save(tags, siteID: siteID)
                }
            }
            pendingWrites[siteID] = nil
        }
    }
}

private actor TagIndexDisk {
    func load(siteID: String) -> [String: BooruTagType] {
        guard let url = cacheURL(siteID: siteID),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(TagIndexFile.self, from: data),
              file.siteID == siteID else {
            return [:]
        }

        var map: [String: BooruTagType] = [:]
        for (name, raw) in file.tags where !name.isEmpty {
            let type = BooruTagType(moebooruRaw: raw)
            // Old files mixed actual general tags with failed lookups.
            if file.formatVersion != nil || type != .general {
                map[name] = type
            }
        }
        return map
    }

    func save(_ tags: [String: BooruTagType], siteID: String) {
        guard let url = cacheURL(siteID: siteID) else { return }
        let file = TagIndexFile(
            siteID: siteID,
            savedAt: Date(),
            tags: tags.mapValues(\.rawValue),
            formatVersion: 2
        )

        guard let data = try? JSONEncoder().encode(file) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func cacheURL(siteID: String) -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("BooruVerse/tag-index", isDirectory: true)
            .appendingPathComponent("\(siteID).json")
    }
}

nonisolated private struct TagIndexFile: Codable {
    let siteID: String
    let savedAt: Date
    let tags: [String: Int]
    let formatVersion: Int?
}
