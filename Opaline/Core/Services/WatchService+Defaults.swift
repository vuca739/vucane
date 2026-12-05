import Foundation

// MARK: - Default parameter convenience extensions

extension SearchService {
    func search(
        query: String,
        completion: @escaping (Result<SearchPage, Error>) -> Void
    ) {
        search(
            query: query,
            filters: nil,
            continuation: nil,
            cancellationToken: nil,
            completion: completion
        )
    }
}

extension WatchService {
    func fetchWatchPage(
        video: Video,
        completion: @escaping (Result<WatchPage, Error>) -> Void
    ) {
        fetchWatchPage(
            video: video,
            cancellationToken: nil,
            completion: completion
        )
    }

    func fetchDirectPlayback(
        videoId: String,
        client: PlaybackClient,
        poToken: String? = nil,
        completion: @escaping (
            Result<DirectPlaybackInfo, Error>
        ) -> Void
    ) {
        fetchDirectPlayback(
            videoId: videoId,
            client: client,
            poToken: poToken,
            cancellationToken: nil,
            completion: completion
        )
    }

    func fetchComments(
        videoId: String,
        continuation: String? = nil,
        completion: @escaping (
            Result<CommentsPage, Error>
        ) -> Void
    ) {
        fetchComments(
            videoId: videoId,
            continuation: continuation,
            cancellationToken: nil,
            completion: completion
        )
    }
}

extension WatchService {
    /// Services that know nothing of live chat simply have none.
    func fetchLiveChatContinuation(
        videoId: String,
        cancellationToken: CancellationToken?,
        completion: @escaping (Result<String?, Error>) -> Void
    ) {
        completion(.success(nil))
    }

    func fetchLiveChat(
        continuation: String,
        cancellationToken: CancellationToken?,
        completion: @escaping (Result<LiveChatBatch, Error>) -> Void
    ) {
        completion(.failure(APIError.notReady))
    }

    func fetchLiveChatSendParams(
        continuation: String,
        cancellationToken: CancellationToken?,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        completion(.failure(APIError.notReady))
    }

    func sendLiveChatMessage(
        params: String,
        text: String,
        cancellationToken: CancellationToken?,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        completion(.failure(APIError.notReady))
    }
}

extension EngagementService {
    func subscribeToChannel(
        channelId: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        subscribeToChannel(
            channelId: channelId,
            cancellationToken: nil,
            completion: completion
        )
    }

    func unsubscribeFromChannel(
        channelId: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        unsubscribeFromChannel(
            channelId: channelId,
            cancellationToken: nil,
            completion: completion
        )
    }
}
