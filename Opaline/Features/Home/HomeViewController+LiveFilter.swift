import Foundation

// MARK: - Live tab: only channels the viewer follows

extension HomeViewController {
    /// Stores and shows a loaded destination page. The live page is first
    /// narrowed to the channels this viewer subscribes to or has watched.
    func finishCategory(_ browseId: String, page: FeedPage) {
        guard browseId == BrowseID.liveDestination else {
            categoryCache[browseId] = page
            setPage(page)
            return
        }
        let generation = feedGeneration
        AppCache.shared.loadSubscribedChannels { [weak self] channels in
            DispatchQueue.main.async {
                guard let self, self.feedGeneration == generation else {
                    return
                }
                let watched = self.watchedChannels(subscribed: channels ?? [])
                let result = Self.narrowedLivePage(page, to: watched)
                self.categoryCache[browseId] = result
                self.setPage(result)
            }
        }
    }

    private func watchedChannels(
        subscribed: [SubscribedChannel]
    ) -> (ids: Set<String>, names: Set<String>) {
        var ids = Set(subscribed.map { $0.id })
        var names = Set(subscribed.map { $0.title.lowercased() })
        let feeds = [
            AppCache.shared.cachedHistoryFeed(),
            AppCache.shared.cachedSubscriptionsFeed()
        ]
        for video in feeds.compactMap({ $0 }).flatMap({ $0.videos }) {
            if let id = video.channelId {
                ids.insert(id)
            }
            names.insert(video.channelName.lowercased())
        }
        return (ids, names)
    }

    /// Keeps live videos from watched channels. An empty result (nothing
    /// known about the viewer yet) falls back to the full page.
    static func narrowedLivePage(
        _ page: FeedPage,
        to watched: (ids: Set<String>, names: Set<String>)
    ) -> FeedPage {
        guard !watched.ids.isEmpty || !watched.names.isEmpty else {
            return page
        }
        func isWatched(_ video: Video) -> Bool {
            if let id = video.channelId, watched.ids.contains(id) {
                return true
            }
            return watched.names.contains(video.channelName.lowercased())
        }
        var videos: [Video] = []
        var shelves: [FeedShelf] = []
        var index = 0
        let sourceShelves = page.shelves
            ?? [FeedShelf(title: nil, count: page.videos.count)]
        for shelf in sourceShelves {
            let end = min(index + shelf.count, page.videos.count)
            let kept = page.videos[index..<end].filter(isWatched)
            index = end
            if !kept.isEmpty {
                videos += kept
                shelves.append(
                    FeedShelf(
                        title: shelf.title,
                        count: kept.count,
                        continuation: shelf.continuation
                    )
                )
            }
        }
        guard !videos.isEmpty else {
            return page
        }
        var result = page
        result.videos = videos
        result.shelves = shelves
        return result
    }
}
