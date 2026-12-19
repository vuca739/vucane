import Foundation

extension InnertubeClient {
    func executeDirectPlayback(
        videoId: String,
        client: PlaybackClient,
        token: String,
        poToken: String? = nil,
        visitorData: String? = nil,
        signatureTimestamp: Int? = nil,
        cancellationToken: CancellationToken? = nil,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        performDirectPlaybackRequest(
            videoId: videoId,
            client: client,
            token: token,
            poToken: poToken,
            visitorData: visitorData,
            signatureTimestamp: signatureTimestamp,
            cancellationToken: cancellationToken,
            completion: completion
        )
    }

    private func performDirectPlaybackRequest(
        videoId: String,
        client: PlaybackClient,
        token: String,
        poToken: String?,
        visitorData: String?,
        signatureTimestamp: Int?,
        cancellationToken: CancellationToken?,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        let body = buildDirectPlaybackBody(
            videoId: videoId,
            client: client,
            poToken: poToken,
            signatureTimestamp: signatureTimestamp
        )
        let headers = client.apiHeaders(token: token, visitorData: visitorData)
        let playerURL = "\(baseURL)\(client.playerURL)"
        var hitBotCheck = false
        execute(
            urlString: playerURL,
            body: body,
            headers: headers,
            cancellationToken: cancellationToken,
            sendsCookies: client.sendsCookies,
            isPlayback: true,
            logTag: "directPlayback(\(client.name))"
        ) { json -> DirectPlaybackInfo? in
            Self.parseDirectPlayback(
                json: json,
                videoId: videoId,
                client: client
            ) { hitBotCheck = true }
        } completion: { result in
            self.completeDirectPlayback(
                result,
                visitorData: visitorData,
                hitBotCheck: hitBotCheck,
                completion: completion
            )
        }
    }

    private func completeDirectPlayback(
        _ result: Result<DirectPlaybackInfo, Error>,
        visitorData: String?,
        hitBotCheck: Bool,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        let result = result.map { $0.fillingVisitorData(visitorData) }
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
        signatureTimestamp: Int? = nil
    ) -> [String: Any] {
        var body = client.innertubeContext
        body["videoId"] = videoId
        body["contentCheckOk"] = true
        body["racyCheckOk"] = true
        var playbackCtx: [String: Any] = ["html5Preference": "HTML5_PREF_WANTS"]
        if let sts = signatureTimestamp {
            playbackCtx["signatureTimestamp"] = sts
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
