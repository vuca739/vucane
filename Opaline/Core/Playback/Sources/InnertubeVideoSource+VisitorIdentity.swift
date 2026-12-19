import Foundation

// MARK: - Visitor identity retries

private enum VisitorIdentityRetryPolicy {
    static let maxAttempts = 3
    static let attestationError = NSError(
        domain: "InnertubeVideoSource",
        code: 2,
        userInfo: [
            NSLocalizedDescriptionKey:
                "VisionOS stream requires a different visitor identity"
        ]
    )
}

private struct VisitorIdentityAttempt {
    let videoId: String
    let cancellationToken: CancellationToken?
    let index: Int
}

extension InnertubeVideoSource {
    /// Fetches this client's player response, retrying VisionOS visitor IDs
    /// when the response's signed stream URLs carry the attestation A/B marker.
    func fetchInfo(
        videoId: String,
        cancellation: CancellationToken?,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        fetchInfo(
            videoId: videoId,
            cancellation: cancellation,
            visitorIdentityAttempt: 0,
            completion: completion
        )
    }

    private func fetchInfo(
        videoId: String,
        cancellation: CancellationToken?,
        visitorIdentityAttempt: Int,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        currentVideoId = videoId
        mintingTokenIfNeeded(videoId: videoId) { [weak self] poToken in
            guard let self else {
                return
            }
            self.apiClient.fetchDirectPlayback(
                videoId: videoId,
                client: self.client,
                poToken: poToken,
                cancellationToken: cancellation
            ) { [weak self] result in
                guard let self else {
                    return
                }
                self.handleVisitorIdentityResult(
                    result,
                    attempt: VisitorIdentityAttempt(
                        videoId: videoId,
                        cancellationToken: cancellation,
                        index: visitorIdentityAttempt
                    ),
                    completion: completion
                )
            }
        }
    }

    private func handleVisitorIdentityResult(
        _ result: Result<DirectPlaybackInfo, Error>,
        attempt: VisitorIdentityAttempt,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        guard case .success(let info) = result,
              requiresFreshVisitorIdentity(info) else {
            completion(result)
            return
        }
        guard attempt.index + 1 < VisitorIdentityRetryPolicy.maxAttempts else {
            AppLog.player(
                "VISIONOS pcm2=yes persisted after "
                    + "\(VisitorIdentityRetryPolicy.maxAttempts) visitor IDs; "
                    + "skipping this client"
            )
            completion(.failure(VisitorIdentityRetryPolicy.attestationError))
            return
        }
        let nextAttempt = attempt.index + 1
        AppLog.player(
            "VISIONOS pcm2=yes — refreshing visitor identity "
                + "\(nextAttempt + 1)/\(VisitorIdentityRetryPolicy.maxAttempts)"
        )
        InnertubeSession.invalidateVisitorIdentity(
            reason: "VISIONOS pcm2=yes attestation A/B test",
            bumpGeneration: false
        )
        fetchInfo(
            videoId: attempt.videoId,
            cancellation: attempt.cancellationToken,
            visitorIdentityAttempt: nextAttempt,
            completion: completion
        )
    }

    private func requiresFreshVisitorIdentity(
        _ info: DirectPlaybackInfo
    ) -> Bool {
        guard client.name == "VISIONOS" else {
            return false
        }
        return info.allDashVideoFormats.contains { format in
            let queryItems = URLComponents(
                url: format.url,
                resolvingAgainstBaseURL: false
            )?.queryItems ?? []
            return queryItems.contains {
                $0.name == "pcm2" && $0.value == "yes"
            }
        }
    }
}
