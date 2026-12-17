import Foundation

// MARK: - Live tab: personalized ranking without hiding discovery

extension HomeViewController {
    /// Keeps YouTube's full live recommendations, then ranks familiar
    /// channels above related and new channels.
    func finishCategory(_ browseId: String, page: FeedPage) {
        guard browseId == BrowseID.liveDestination else {
            categoryCache[browseId] = page
            setPage(page)
            return
        }

        let generation = feedGeneration
        LiveChannelFilter.loadPreferences { [weak self] preferences in
            guard let self, self.feedGeneration == generation else {
                return
            }
            let result = LiveChannelFilter.personalize(
                page,
                preferences: preferences,
                feedRuns: self.feedRuns
            )
            self.categoryCache[browseId] = result
            self.setPage(result)
        }
    }
}

// MARK: - Ranking

enum LiveChannelFilter {
    struct Preferences {
        let subscribed: [SubscribedChannel]
        let history: [Video]
        let subscriptionVideos: [Video]
    }

    private typealias Scores = (ids: [String: Int], names: [String: Int])

    /// Loads local caches only; this does not make extra network requests.
    static func loadPreferences(completion: @escaping (Preferences) -> Void) {
        let cache = AppCache.shared
        let group = DispatchGroup()
        var subscribed: [SubscribedChannel] = []
        var history: [Video] = []
        var subscriptionVideos: [Video] = []

        group.enter()
        cache.loadSubscribedChannels { channels in
            subscribed = channels ?? []
            group.leave()
        }
        group.enter()
        cache.loadHistoryFeed { page in
            history = page?.videos ?? []
            group.leave()
        }
        group.enter()
        cache.loadSubscriptionsFeed { page in
            subscriptionVideos = page?.videos ?? []
            group.leave()
        }
        group.notify(queue: .main) {
            completion(Preferences(
                subscribed: subscribed,
                history: history,
                subscriptionVideos: subscriptionVideos
            ))
        }
    }

    /// Home shelves about live streams ("Live recommended" and the like)
    /// are folded into the Live tab instead of getting chips of their own.
    static func isLiveTitle(_ title: String?) -> Bool {
        let lower = title?.lowercased() ?? ""
        return lower.contains("trực tiếp") || lower.contains("live")
    }

    /// Adds live shelves from Home, then ranks the full result. Unfamiliar
    /// channels remain visible for discovery.
    static func personalize(
        _ page: FeedPage,
        preferences: Preferences,
        feedRuns: [FeedRun]
    ) -> FeedPage {
        let merged = merge(page, withFeedRuns: feedRuns)
        let scores = channelScores(preferences)
        return ranked(merged, scores: scores)
    }

    /// Appends live shelves from Home, skipping videos already listed.
    private static func merge(
        _ page: FeedPage,
        withFeedRuns runs: [FeedRun]
    ) -> FeedPage {
        var seen = Set(page.videos.map { $0.id })
        var result = page
        var shelves = page.shelves
            ?? [FeedShelf(title: nil, count: page.videos.count)]
        for run in runs where isLiveTitle(run.title) {
            let fresh = run.videos.filter { seen.insert($0.id).inserted }
            guard !fresh.isEmpty else {
                continue
            }
            result.videos += fresh
            shelves.append(FeedShelf(title: run.title, count: fresh.count))
        }
        result.shelves = shelves
        return result
    }

    /// Scores IDs first and uses channel names when IDs are unavailable.
    private static func channelScores(_ preferences: Preferences) -> Scores {
        var ids: [String: Int] = [:]
        var names: [String: Int] = [:]
        for channel in preferences.subscribed {
            add(
                1_000,
                id: channel.id,
                name: channel.title,
                ids: &ids,
                names: &names
            )
        }
        for video in preferences.subscriptionVideos {
            add(800, video: video, ids: &ids, names: &names)
        }
        for video in preferences.history {
            add(500, video: video, ids: &ids, names: &names)
        }
        return (ids, names)
    }

    private static func add(
        _ points: Int,
        video: Video,
        ids: inout [String: Int],
        names: inout [String: Int]
    ) {
        add(
            points,
            id: video.channelId,
            name: video.channelName,
            ids: &ids,
            names: &names
        )
    }

    private static func add(
        _ points: Int,
        id: String?,
        name: String,
        ids: inout [String: Int],
        names: inout [String: Int]
    ) {
        if let id, !id.isEmpty {
            ids[id, default: 0] += points
        }
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !key.isEmpty {
            names[key, default: 0] += points
        }
    }

    private struct RankedShelf {
        let shelf: FeedShelf
        let videos: [Video]
        let priority: Int
        let originalOrder: Int
    }

    /// Sorts shelf groups and videos by relevance, retaining each token.
    private static func ranked(_ page: FeedPage, scores: Scores) -> FeedPage {
        var result = page
        let shelves = page.shelves
            ?? [FeedShelf(title: nil, count: page.videos.count)]
        let groups = rankedShelves(shelves, videos: page.videos, scores: scores)
        result.videos = groups.flatMap(\.videos)
        result.shelves = groups.map(\.shelf)
        return result
    }

    private static func rankedShelves(
        _ shelves: [FeedShelf],
        videos: [Video],
        scores: Scores
    ) -> [RankedShelf] {
        var groups: [RankedShelf] = []
        var index = 0
        for (order, shelf) in shelves.enumerated() {
            let end = min(index + shelf.count, videos.count)
            let segment = index < end ? Array(videos[index..<end]) : []
            groups.append(makeRankedShelf(
                shelf,
                videos: segment,
                order: order,
                scores: scores
            ))
            index = end
        }
        if index < videos.count {
            let remainder = Array(videos.dropFirst(index))
            let shelf = FeedShelf(title: nil, count: remainder.count)
            groups.append(makeRankedShelf(
                shelf,
                videos: remainder,
                order: groups.count,
                scores: scores
            ))
        }
        return groups.sorted {
            $0.priority == $1.priority
                ? $0.originalOrder < $1.originalOrder
                : $0.priority > $1.priority
        }
    }

    private static func makeRankedShelf(
        _ shelf: FeedShelf,
        videos: [Video],
        order: Int,
        scores: Scores
    ) -> RankedShelf {
        let ordered = rankedSegment(videos, scores: scores)
        let resized = FeedShelf(
            title: shelf.title,
            count: ordered.count,
            continuation: shelf.continuation
        )
        let priority = ordered.map { score($0, scores: scores) }.max() ?? 0
        return RankedShelf(
            shelf: resized,
            videos: ordered,
            priority: priority,
            originalOrder: order
        )
    }

    private static func rankedSegment(_ videos: [Video], scores: Scores) -> [Video] {
        videos.enumerated().sorted { lhs, rhs in
            let left = score(lhs.element, scores: scores)
            let right = score(rhs.element, scores: scores)
            return left == right ? lhs.offset < rhs.offset : left > right
        }.map(\.element)
    }

    private static func score(_ video: Video, scores: Scores) -> Int {
        if let id = video.channelId, let value = scores.ids[id] {
            return value
        }
        return scores.names[video.channelName.lowercased()] ?? 0
    }
}
