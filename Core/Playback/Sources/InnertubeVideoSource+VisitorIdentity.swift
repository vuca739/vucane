import Foundation

// MARK: - Visitor identity retry policy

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

private enum VisitorIdentityRetryCoordinator {
    private static let lock = NSLock()
    private static var attemptsByVideo: [String: Int] = [:]

    static func isExhausted(for videoId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (attemptsByVideo[videoId] ?? 0) >= VisitorIdentityRetryPolicy.maxAttempts
    }

    static func recordRejection(for videoId: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let attempts = (attemptsByVideo[videoId] ?? 0) + 1
        attemptsByVideo[videoId] = attempts
        return attempts
    }

    static func reset(for videoId: String) {
        lock.lock()
        attemptsByVideo[videoId] = nil
        lock.unlock()
    }
}

extension InnertubeVideoSource {
    /// Reset the per-video budget when a new playback chain is started.
    static func resetVisitorIdentityAttempts(for videoId: String) {
        VisitorIdentityRetryCoordinator.reset(for: videoId)
    }

    /// Fetches this client's player response. VisionOS responses whose signed
    /// URLs carry `pcm2=yes` are retried with a new visitor identity.
    /// Responses are cached only for the same video/client/token generation.
    func fetchInfo(
        videoId: String,
        cancellation: CancellationToken?,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        guard client.name != "VISIONOS"
                || !VisitorIdentityRetryCoordinator.isExhausted(for: videoId) else {
            AppLog.player("VISIONOS visitor identity attempts exhausted; skipping client")
            completion(.failure(VisitorIdentityRetryPolicy.attestationError))
            return
        }
        currentVideoId = videoId
        if deliveryFactory.label == "sabr" { WebsiteSessionCapture.shared.start(videoId: videoId) }
        mintingTokenIfNeeded(videoId: videoId) { [weak self] poToken in
            self?.fetchInfoWithToken(
                poToken,
                videoId: videoId,
                cancellation: cancellation,
                completion: completion
            )
        }
    }

    private func fetchInfoWithToken(
        _ poToken: String?,
        videoId: String,
        cancellation: CancellationToken?,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        guard cancellation?.isCancelled != true else {
            return
        }
        let cacheKey = PlaybackResponseCache.key(
            videoId: videoId,
            client: client,
            poToken: poToken
        )
        if let cached = PlaybackResponseCache.value(for: cacheKey) {
            AppLog.player(
                "player response cache hit: video=\(videoId), client=\(client.name)"
            )
            completion(.success(cached))
            return
        }
        requestPlaybackInfo(
            poToken,
            videoId: videoId,
            cancellation: cancellation,
            completion: completion
        )
    }

    private func requestPlaybackInfo(
        _ poToken: String?,
        videoId: String,
        cancellation: CancellationToken?,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        let cacheKey = PlaybackResponseCache.key(
            videoId: videoId,
            client: client,
            poToken: poToken
        )
        apiClient.fetchDirectPlayback(
            videoId: videoId,
            client: client,
            poToken: poToken,
            cancellationToken: cancellation
        ) { [weak self] result in
            guard let self, cancellation?.isCancelled != true else {
                return
            }
            self.handleVisitorIdentityResult(
                result,
                videoId: videoId,
                cancellation: cancellation
            ) { validated in
                if case .success(let info) = validated {
                    PlaybackResponseCache.store(info, for: cacheKey)
                }
                completion(validated)
            }
        }
    }

    private func handleVisitorIdentityResult(
        _ result: Result<DirectPlaybackInfo, Error>,
        videoId: String,
        cancellation: CancellationToken?,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        guard case .success(let info) = result else {
            completion(result)
            return
        }
        guard requiresFreshVisitorIdentity(info) else {
            VisitorIdentityRetryCoordinator.reset(for: videoId)
            completion(result)
            return
        }
        retryWithFreshVisitorIdentity(
            videoId: videoId,
            cancellation: cancellation,
            completion: completion
        )
    }

    private func retryWithFreshVisitorIdentity(
        videoId: String,
        cancellation: CancellationToken?,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        let attempt = VisitorIdentityRetryCoordinator.recordRejection(for: videoId)
        guard attempt < VisitorIdentityRetryPolicy.maxAttempts else {
            AppLog.player(
                "VISIONOS pcm2=yes persisted after "
                    + "\\(VisitorIdentityRetryPolicy.maxAttempts) visitor IDs; "
                    + "skipping this client"
            )
            completion(.failure(VisitorIdentityRetryPolicy.attestationError))
            return
        }
        AppLog.player(
            "VISIONOS pcm2=yes — refreshing visitor identity "
                + "\\(attempt + 1)/\\(VisitorIdentityRetryPolicy.maxAttempts)"
        )
        VisitorIdentityProvider.shared.discardVisitorData(for: client)
        InnertubeSession.invalidateVisitorIdentity(
            reason: "VISIONOS pcm2=yes attestation A/B test",
            bumpGeneration: false
        )
        fetchInfo(
            videoId: videoId,
            cancellation: cancellation,
            completion: completion
        )
    }

    private func requiresFreshVisitorIdentity(
        _ info: DirectPlaybackInfo
    ) -> Bool {
        guard client.name == "VISIONOS" else {
            return false
        }
        return info.allDashVideoFormats.contains(where: hasAttestationMarker)
            || info.allDashAudioFormats.contains(where: hasAttestationMarker)
    }

    private func hasAttestationMarker(_ format: DashFormatInfo) -> Bool {
        let queryItems = URLComponents(
            url: format.url,
            resolvingAgainstBaseURL: false
        )?.queryItems ?? []
        return queryItems.contains {
            $0.name == "pcm2" && $0.value == "yes"
        }
    }
}
