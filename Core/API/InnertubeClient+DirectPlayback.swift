import Foundation

private struct DirectPlaybackRequest {
    let videoId: String
    let client: PlaybackClient
    let token: String
    let poToken: String?
    let visitorData: String?
    let signatureTimestamp: Int?
    let reloadPlaybackToken: String?
    let cancellationToken: CancellationToken?
}

extension InnertubeClient {
    func executeDirectPlayback(
        videoId: String,
        client: PlaybackClient,
        token: String,
        poToken: String? = nil,
        visitorData: String? = nil,
        signatureTimestamp: Int? = nil,
        reloadPlaybackToken: String? = nil,
        cancellationToken: CancellationToken? = nil,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        let request = DirectPlaybackRequest(
            videoId: videoId,
            client: client,
            token: token,
            poToken: poToken,
            visitorData: visitorData,
            signatureTimestamp: signatureTimestamp,
            reloadPlaybackToken: reloadPlaybackToken,
            cancellationToken: cancellationToken
        )
        performDirectPlaybackRequest(request, completion: completion)
    }

    private func performDirectPlaybackRequest(
        _ request: DirectPlaybackRequest,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        let body = buildDirectPlaybackBody(
            videoId: request.videoId,
            client: request.client,
            poToken: request.poToken,
            signatureTimestamp: request.signatureTimestamp,
            reloadPlaybackToken: request.reloadPlaybackToken
        )
        let headers = request.client.apiHeaders(
            token: request.token,
            visitorData: request.visitorData
        )
        sendDirectPlaybackRequest(
            request,
            body: body,
            headers: headers,
            completion: completion
        )
    }

    private func sendDirectPlaybackRequest(
        _ request: DirectPlaybackRequest,
        body: [String: Any],
        headers: [String: String],
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        var hitBotCheck = false
        execute(
            urlString: "\(baseURL)\(request.client.playerURL)",
            body: body,
            headers: headers,
            cancellationToken: request.cancellationToken,
            sendsCookies: request.client.sendsCookies,
            isPlayback: true,
            logTag: "directPlayback(\(request.client.name))"
        ) { json -> DirectPlaybackInfo? in
            Self.parseDirectPlayback(
                json: json,
                videoId: request.videoId,
                client: request.client,
                onVisitorData: { responseVisitorData in
                    guard request.cancellationToken?.isCancelled != true else { return }
                    let didRotateVisitorID = VisitorIdentityProvider.shared.updateVisitorData(
                        responseVisitorData,
                        for: request.client,
                        authorization: request.token.isEmpty ? nil : request.token
                    )
                    if didRotateVisitorID {
                        InnertubeSession.advanceIdentityGeneration(
                            reason: "player response issued a new Visitor ID"
                        )
                    }
                },
                onBotCheck: {
                    guard request.cancellationToken?.isCancelled != true else { return }
                    hitBotCheck = true
                }
            )
        } completion: { result in
            self.completeDirectPlayback(
                result,
                request: request,
                hitBotCheck: hitBotCheck,
                completion: completion
            )
        }
    }

    private func completeDirectPlayback(
        _ result: Result<DirectPlaybackInfo, Error>,
        request: DirectPlaybackRequest,
        hitBotCheck: Bool,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        let result = result.map { $0.fillingVisitorData(request.visitorData) }

        // Keep the signed-out LOGIN_REQUIRED tied to this video until the
        // fallback chain knows whether another anonymous client can play it.
        // Immediate eviction would rotate fresh IDs on age-restricted videos.
        if hitBotCheck, request.token.isEmpty,
           request.cancellationToken?.isCancelled != true,
           let playbackID = request.cancellationToken?.identifier {
            VisitorIdentityProvider.shared.noteBotCheckedVisitorData(
                playbackID: playbackID,
                client: request.client,
                visitorData: request.visitorData
            )
        }

        // A bot check is worth telling the user about — "playback failed"
        // sends them hunting for a problem in the app.
        if case .failure = result, hitBotCheck {
            completion(.failure(APIError.botCheck))
        } else {
            completion(result)
        }
    }
}

private extension InnertubeClient {
    func buildDirectPlaybackBody(
        videoId: String,
        client: PlaybackClient,
        poToken: String?,
        signatureTimestamp: Int? = nil,
        reloadPlaybackToken: String? = nil
    ) -> [String: Any] {
        var body = client.innertubeContext
        body["videoId"] = videoId
        body["contentCheckOk"] = true
        body["racyCheckOk"] = true
        var playbackCtx: [String: Any] = ["html5Preference": "HTML5_PREF_WANTS"]
        if let sts = signatureTimestamp {
            playbackCtx["signatureTimestamp"] = sts
        }
        if let reloadPlaybackToken, !reloadPlaybackToken.isEmpty {
            playbackCtx["reloadPlaybackParams"] = ["token": reloadPlaybackToken]
        }
        body["playbackContext"] = ["contentPlaybackContext": playbackCtx]
        if let poToken, !poToken.isEmpty {
            body["serviceIntegrityDimensions"] = [
                "poToken": poToken
            ]
        }
        client.decoratePlayerBody(&body)
        return body
    }
}

private extension DirectPlaybackInfo {
    func fillingVisitorData(_ fallback: String?) -> DirectPlaybackInfo {
        guard visitorData == nil, let fallback else {
            return self
        }
        var copy = self
        copy.visitorData = fallback
        return copy
    }
}
