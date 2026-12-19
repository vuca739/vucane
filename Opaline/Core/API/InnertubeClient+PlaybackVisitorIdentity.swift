import Foundation

private struct PlaybackRequestContext {
    let videoId: String
    let client: PlaybackClient
    let token: String
    let poToken: String?
    let signatureTimestamp: Int?
    let cancellationToken: CancellationToken?
}

extension InnertubeClient {
    func oauthPlayback(
        videoId: String,
        playbackClient: PlaybackClient,
        poToken: String? = nil,
        cancellation: CancellationToken? = nil,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        OAuthClient.shared.validToken { [weak self] result in
            guard cancellation?.isCancelled != true else {
                return
            }
            guard let self else {
                return
            }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let token):
                let timestamps = SignatureTimestampService.shared
                let resolve = playbackClient.needsSignatureSolver
                    ? timestamps.tvSignatureTimestamp
                    : timestamps.fetch
                resolve { [weak self] signatureTimestamp in
                    guard let self else {
                        return
                    }
                    let request = PlaybackRequestContext(
                        videoId: videoId,
                        client: playbackClient,
                        token: token,
                        poToken: poToken,
                        signatureTimestamp: signatureTimestamp,
                        cancellationToken: cancellation
                    )
                    self.withPlaybackVisitorData(for: request) { visitorData in
                        self.executePlayback(
                            request,
                            visitorData: visitorData,
                            completion: completion
                        )
                    }
                }
            }
        }
    }

    func anonymousPlayback(
        videoId: String,
        playbackClient: PlaybackClient,
        poToken: String? = nil,
        cancellation: CancellationToken? = nil,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        let request = PlaybackRequestContext(
            videoId: videoId,
            client: playbackClient,
            token: "",
            poToken: poToken,
            signatureTimestamp: nil,
            cancellationToken: cancellation
        )
        withPlaybackVisitorData(for: request) { [weak self] visitorData in
            self?.executePlayback(
                request,
                visitorData: visitorData,
                completion: completion
            )
        }
    }

    private func withPlaybackVisitorData(
        for request: PlaybackRequestContext,
        completion: @escaping (String?) -> Void
    ) {
        VisitorIdentityProvider.shared.fetchVisitorData(for: request.client) {
            [weak self] visitorData in
            guard let self else {
                return
            }
            guard request.cancellationToken?.isCancelled != true else {
                return
            }
            if let visitorData {
                completion(visitorData)
                return
            }
            if let cached = self.session.visitorData {
                completion(cached)
                return
            }
            guard request.token.isEmpty else {
                completion(nil)
                return
            }
            self.fetchVisitorData(
                videoId: request.videoId,
                cancellationToken: request.cancellationToken
            ) { fallback in
                if let fallback {
                    self.session.visitorData = fallback
                }
                completion(fallback)
            }
        }
    }

    private func executePlayback(
        _ request: PlaybackRequestContext,
        visitorData: String?,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        executeDirectPlayback(
            videoId: request.videoId,
            client: request.client,
            token: request.token,
            poToken: request.poToken,
            visitorData: visitorData,
            signatureTimestamp: request.signatureTimestamp,
            cancellationToken: request.cancellationToken
        ) { result in
            if case .success(let info) = result {
                VisitorIdentityProvider.shared.updateVisitorData(
                    info.visitorData,
                    for: request.client
                )
            }
            completion(result)
        }
    }
}
