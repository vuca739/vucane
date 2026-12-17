import Foundation

// MARK: - Live tab: personalized ranking without hiding discovery

extension HomeViewController {
    /// Keeps YouTube's full live recommendations, then ranks channels the
    /// viewer follows or has watched above related and new channels.
    func finishCategory(_ browseId: String, page: FeedPage) {
        guard browseId == BrowseID.liveDestination else {
            categoryCache[browseId] = page
            setPage(page)
            return
        }

        let generation = feedGeneration
        let cache = AppCache.shared
        let group = DispatchGroup()
        var subscribedChannels: [SubscribedChannel] = []
        var historyVideos: [Video] = []
        var subscriptionVideos: [Video] = []

        group.enter()
        cache.loadSubscribedChannels { channels in
            subscribedChannels = channels ?? []
            group.leave()
        }

        group.enter()
        cache.loadHistoryFeed { history in
            historyVideos = history?.videos ?? []
            group.leave()
        }

        group.enter()
        cache.loadSubscriptionsFeed { subscriptions in
            subscriptionVideos = subscriptions?.videos ?? []
            group.leave()
        }

        group.notify(queue: .main) { [weak self] in
            guard let self, self.feedGeneration == generation else {
                return
            }
            let result = LiveChannelFilter.personalize(
                page,
                subscribed: subscribedChannels,
                history: historyVideos,
                subscriptionVideos: subscriptionVideos,
                feedRuns: self.feedRuns
            )
            self.categoryCache[browseId] = result
            self.setPage(result)
        }
    }
}

// MARK: - Ranking

enum LiveChannelFilter {
    /// Home shelves about live streams ("Live recommended" and the like)
    /// are folded into the Live tab instead of getting chips of their own.
    static func isLiveTitle(_ title: String?) -> Bool {
        let lower = title?.lowercased() ?? ""
        return lower.contains("trực tiếp") || lower.contains("live")
    }

    /// Adds live shelves from the home feed, then ranks the full result.
    /// Unfamiliar channels are deliberately retained for discovery.
    static func personalize(
        _ page: FeedPage,
        subscribed: [SubscribedChannel],
        history: [Video],
        subscriptionVideos: [Video],
        feedRuns: [FeedRun]
    ) -> FeedPage {
        let merged = merge(page, withFeedRuns: feedRuns)
        let scores = channelScores(
            subscribed: subscribed,
            history: history,
            subscriptionVideos: subscriptionVideos
        )
        return ranked(merged, scores: scores)
    }

    /// Appends the feed's live shelves, skipping videos already listed.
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

    /// Scores channel IDs first and channel names as a fallback for cards
    /// whose renderer did not include a channel ID.
    private static func channelScores(
        subscribed: [SubscribedChannel],
        history: [Video],
        subscriptionVideos: [Video]
    ) -> (ids: [String: Int], names: [String: Int]) {
        var ids: [String: Int] = [:]
        var names: [String: Int] = [:]

        for channel in subscribed {
            add(1_000, id: channel.id, name: channel.title, ids: &ids, names: &names)
        }
        for video in subscriptionVideos {
            add(800, video: video, ids: &ids, names: &names)
        }
        for video in history {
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

    /// Sorts within each existing shelf, preserving YouTube's shelf layout
    /// and continuation boundaries. Every candidate remains in the result.
    private static func ranked(
        _ page: FeedPage,
        scores: (ids: [String: Int], names: [String: Int])
    ) -> FeedPage {
        var result = page
        let shelves = page.shelves
            ?? [FeedShelf(title: nil, count: page.videos.count)]
        var videos: [Video] = []
        var index = 0

        for shelf in shelves {
            let end = min(index + shelf.count, page.videos.count)
            guard index < end else {
                continue
            }
            let segment = Array(page.videos[index..<end])
            let ordered = segment.enumerated().sorted { lhs, rhs in
                let left = score(lhs.element, scores: scores)
                let right = score(rhs.element, scores: scores)
                return left == right ? lhs.offset < rhs.offset : left > right
            }
            videos += ordered.map(\.element)
            index = end
        }

        if index < page.videos.count {
            videos += page.videos.dropFirst(index)
        }
        result.videos = videos
        return result
    }

    private static func score(
        _ video: Video,
        scores: (ids: [String: Int], names: [String: Int])
    ) -> Int {
        if let id = video.channelId, let value = scores.ids[id] {
            return value
        }
        return scores.names[video.channelName.lowercased()] ?? 0
    }
}
