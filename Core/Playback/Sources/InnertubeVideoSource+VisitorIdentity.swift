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
    /// One budget per playback operation. A video can be open in the player,
    /// queue previews and a quality probe at the same time; they must not
    /// consume each other's attestation attempts.
    private static var attemptsByPlayback: [UUID: Int] = [:]

    static func isExhausted(for playbackID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (attemptsByPlayback[playbackID] ?? 0) >= VisitorIdentityRetryPolicy.maxAttempts
    }

    static func recordRejection(for playbackID: UUID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let attempts = (attemptsByPlayback[playbackID] ?? 0) + 1
        attemptsByPlayback[playbackID] = attempts
        return attempts
    }

    static func reset(for playbackID: UUID) {
        lock.lock()
        attemptsByPlayback.removeValue(forKey: playbackID)
        lock.unlock()
    }
}

extension InnertubeVideoSource {
    /// Clears a cancelled/replaced chain's operation-scoped retry state.
    static func resetVisitorIdentityAttempts(for playbackID: UUID) {
        VisitorIdentityRetryCoordinator.reset(for: playbackID)
    }

    /// Fetches this client's player response. VisionOS responses whose signed
    /// URLs carry `pcm2=yes` are retried with a new visitor identity.
    /// Responses are cached only for the same video/client/token generation.
    func fetchInfo(
        videoId: String,
        cancellation: CancellationToken?,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        let operationToken = cancellation ?? CancellationToken()
        let playbackID = operationToken.identifier
        guard client.name != "VISIONOS"
                || !VisitorIdentityRetryCoordinator.isExhausted(for: playbackID) else {
            AppLog.player("VISIONOS visitor identity attempts exhausted; skipping client")
            VisitorIdentityRetryCoordinator.reset(for: playbackID)
            completion(.failure(VisitorIdentityRetryPolicy.attestationError))
            return
        }
        currentVideoId = videoId
        if deliveryFactory.label == "sabr" { WebsiteSessionCapture.shared.start(videoId: videoId) }
        mintingTokenIfNeeded(videoId: videoId) { [weak self] poToken in
            self?.fetchInfoWithToken(
                poToken,
                videoId: videoId,
                cancellation: operationToken,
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
            if let playbackID = cancellation?.identifier {
                VisitorIdentityRetryCoordinator.reset(for: playbackID)
            }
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
                if let playbackID = cancellation?.identifier {
                    VisitorIdentityRetryCoordinator.reset(for: playbackID)
                }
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
        guard let playbackID = cancellation?.identifier else {
            completion(result)
            return
        }
        guard case .success(let info) = result else {
            VisitorIdentityRetryCoordinator.reset(for: playbackID)
            completion(result)
            return
        }
        guard requiresFreshVisitorIdentity(info) else {
            VisitorIdentityRetryCoordinator.reset(for: playbackID)
            completion(result)
            return
        }
        retryWithFreshVisitorIdentity(
            videoId: videoId,
            playbackID: playbackID,
            cancellation: cancellation,
            completion: completion
        )
    }

    private func retryWithFreshVisitorIdentity(
        videoId: String,
        playbackID: UUID,
        cancellation: CancellationToken?,
        completion: @escaping (Result<DirectPlaybackInfo, Error>) -> Void
    ) {
        let attempt = VisitorIdentityRetryCoordinator.recordRejection(for: playbackID)
        guard attempt < VisitorIdentityRetryPolicy.maxAttempts else {
            VisitorIdentityRetryCoordinator.reset(for: playbackID)
            AppLog.player(
                "VISIONOS pcm2=yes persisted after "
                    + "\(VisitorIdentityRetryPolicy.maxAttempts) visitor IDs; "
                    + "skipping this client"
            )
            completion(.failure(VisitorIdentityRetryPolicy.attestationError))
            return
        }
        AppLog.player(
            "VISIONOS pcm2=yes — refreshing visitor identity "
                + "\(attempt + 1)/\(VisitorIdentityRetryPolicy.maxAttempts)"
        )
        VisitorIdentityProvider.shared.discardVisitorData(for: client)
        InnertubeSession.clearFallbackVisitorData(
            reason: "VISIONOS pcm2=yes attestation A/B test"
        )
        InnertubeSession.advanceIdentityGeneration(
            reason: "VISIONOS pcm2=yes attestation A/B test"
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
