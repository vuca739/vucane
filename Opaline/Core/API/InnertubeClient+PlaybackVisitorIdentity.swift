import Foundation

private struct PlaybackRequestBase {
    let videoId: String
    let client: PlaybackClient
    let poToken: String?
    let cancellationToken: CancellationToken?
}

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
        let request = PlaybackRequestBase(
            videoId: videoId,
            client: playbackClient,
            poToken: poToken,
            cancellationToken: cancellation
        )
        OAuthClient.shared.validToken { [weak self] result in
            guard let self, cancellation?.isCancelled != true else {
                return
            }
            self.handleOAuthPlaybackToken(
                result,
                request: request,
                completion: completion
            )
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

    private func handleOAuthPlaybackToken(
        _ result: Result<String, Error>,
        request: PlaybackRequestBase,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        switch result {
        case .failure(let error):
            completion(.failure(error))
        case .success(let token):
            let timestamps = SignatureTimestampService.shared
            let resolve = request.client.needsSignatureSolver
                ? timestamps.tvSignatureTimestamp
                : timestamps.fetch
            resolve { [weak self] signatureTimestamp in
                guard let self else {
                    return
                }
                let context = PlaybackRequestContext(
                    videoId: request.videoId,
                    client: request.client,
                    token: token,
                    poToken: request.poToken,
                    signatureTimestamp: signatureTimestamp,
                    cancellationToken: request.cancellationToken
                )
                self.withPlaybackVisitorData(for: context) { visitorData in
                    self.executePlayback(
                        context,
                        visitorData: visitorData,
                        completion: completion
                    )
                }
            }
        }
    }

    private func withPlaybackVisitorData(
        for request: PlaybackRequestContext,
        completion: @escaping (String?) -> Void
    ) {
        VisitorIdentityProvider.shared.fetchVisitorData(\n            for: request.client,\n            authorization: request.token.isEmpty ? nil : request.token\n        ) {
            [weak self] visitorData in
            guard let self, request.cancellationToken?.isCancelled != true else {
                return
            }
            self.resolveVisitorData(
                visitorData,
                for: request,
                completion: completion
            )
        }
    }

    private func resolveVisitorData(
        _ visitorData: String?,
        for request: PlaybackRequestContext,
        completion: @escaping (String?) -> Void
    ) {
        if let visitorData {
            completion(visitorData)
            return
        }
        if let cached = session.visitorData {
            completion(cached)
            return
        }
        guard request.token.isEmpty else {
            completion(nil)
            return
        }
        fetchVisitorData(
            videoId: request.videoId,
            cancellationToken: request.cancellationToken
        ) { [weak self] fallback in
            if let fallback {
                self?.session.visitorData = fallback
            }
            completion(fallback)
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
                    for: request.client,
                    authorization: request.token.isEmpty ? nil : request.token
                )
            }
            completion(result)
        }
    }
}
