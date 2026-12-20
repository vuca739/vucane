import Foundation

// MARK: - Direct Playback Response Parsing

extension InnertubeClient {
    static func parseDirectPlayback(
        json: [String: Any],
        videoId: String,
        client: PlaybackClient,
        onBotCheck: (String?) -> Void
    ) -> DirectPlaybackInfo? {
        guard let info = parseDirectPlaybackInfo(json) else {
            logDirectPlaybackError(
                json: json,
                videoId: videoId,
                client: client
            )
            // LOGIN_REQUIRED is tracked by the fallback chain. Preserve
            // per-client cache entries so its age-aware replacement policy can
            // decide whether the request identity was actually stale.
            if isBotCheck(json) {
                InnertubeSession.invalidateVisitorIdentity(
                    reason: "player LOGIN_REQUIRED",
                    discardClientCaches: false
                )
                let responseVisitorData = (json["responseContext"] as? [String: Any])?[
                    "visitorData"
                ] as? String
                // Morphe updates responseContext.visitorData before inspecting
                // playabilityStatus. YouTube may already have issued a new
                // identity with LOGIN_REQUIRED; retaining it avoids needlessly
                // deleting or re-fetching that fresh value.
                onBotCheck(responseVisitorData)
            }
            return nil
        }
        let hlsFlag = info.hlsManifestURL != nil
        let progFlag = info.progressiveURL != nil
        let avFlag = info.videoURL != nil && info.audioURL != nil
        AppLog.innertube(
            "directPlayback selected (\(client)) \(videoId): "
                + "hls=\(hlsFlag) prog=\(progFlag) v+a=\(avFlag)"
        )
        return info
    }

    static func isBotCheck(_ json: [String: Any]) -> Bool {
        let status = (json["playabilityStatus"]
            as? [String: Any])?["status"] as? String
        return status == "LOGIN_REQUIRED"
    }

    static func logDirectPlaybackError(
        json: [String: Any],
        videoId: String,
        client: PlaybackClient
    ) {
        if let errorObj = json["error"],
           let data = try? JSONSerialization.data(
               withJSONObject: errorObj,
               options: .prettyPrinted
           ),
           let str = String(data: data, encoding: .utf8) {
            AppLog.innertube(
                "directPlayback error (\(client.name)): \(str)"
            )
        }
        logPlayerDebug(
            videoId: videoId,
            contextName: client.name,
            json: json
        )
    }
}
