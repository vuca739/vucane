import Foundation

/// Per-client Innertube visitor identities, persisted for Morphe's 30-day TTL.
final class VisitorIdentityProvider {
    struct CacheEntry: Codable {
        let visitorData: String
        let fetchedAt: Date
    }

    struct InFlightRequest {
        let id: UUID
        var completions: [(String?) -> Void]
    }

    struct PendingBotCheck {
        let cacheKey: String
        let clientIdentityKey: String
        let visitorData: String?
    }

    static let storageKey = "Opaline.innertube.visitorIdentityCache"
    static let cacheLifetime: TimeInterval = 30 * 24 * 60 * 60
    static let minimumVisitorAgeAfterBotCheck: TimeInterval = 60
    static let failureCooldown: TimeInterval = 60
    static let shared = VisitorIdentityProvider()

    let lock = NSLock()
    var cache: [String: CacheEntry]
    var inFlight: [String: InFlightRequest] = [:]
    var retryAfter: [String: Date] = [:]
    var pendingBotChecks: [UUID: PendingBotCheck] = [:]

    private init() {
        cache = Self.loadCache()
    }

    func fetchVisitorData(
        for client: PlaybackClient,
        authorization: String?,
        completion: @escaping (String?) -> Void
    ) {
        let key = cacheKey(for: client, authorization: authorization)
        if let cached = cachedVisitorData(for: key) {
            completion(cached)
            return
        }
        guard !isCoolingDown(key) else {
            completion(nil)
            return
        }
        guard let requestID = beginFetch(for: key, completion: completion) else {
            return
        }
        guard let request = makeRequest(
            for: client,
            authorization: authorization
        ) else {
            finishFetch(for: key, requestID: requestID, value: nil)
            return
        }
        ServiceContainer.transport.send(
            request,
            cancellationToken: nil
        ) { [weak self] result in
            guard let self else {
                return
            }
            let value = self.parseVisitorData(result)
            self.finishFetch(for: key, requestID: requestID, value: value)
        }
    }

    @discardableResult
    func updateVisitorData(
        _ value: String?,
        for client: PlaybackClient,
        authorization: String?
    ) -> Bool {
        guard let value, !value.isEmpty else {
            return false
        }
        return store(value, for: cacheKey(for: client, authorization: authorization))
    }

    func discardVisitorData(
        for client: PlaybackClient,
        authorization: String?
    ) {
        discard(cacheKey(for: client, authorization: authorization))
    }

    /// Invalidates both signed-in and signed-out entries for this client.
    /// Playback sources use this overload when they do not retain OAuth tokens.
    func discardVisitorData(for client: PlaybackClient) {
        discard(client.visitorIdentityKey)
        if client.authorization == .bearer {
            discard(client.visitorIdentityKey + "_SIGNED_OUT")
        }
    }

    /// Holds the first signed-out LOGIN_REQUIRED observed during a playback
    /// chain. The chain resolves it after another anonymous client succeeds,
    /// or retries the original identity once after all configured sources fail.
    func noteBotCheckedVisitorData(
        playbackID: UUID,
        client: PlaybackClient,
        visitorData: String?
    ) {
        let pending = PendingBotCheck(
            cacheKey: cacheKey(for: client, authorization: nil),
            clientIdentityKey: client.visitorIdentityKey,
            visitorData: visitorData
        )
        lock.lock()
        if pendingBotChecks[playbackID] == nil {
            pendingBotChecks[playbackID] = pending
        }
        lock.unlock()
    }

    @discardableResult
    func resolveBotCheckAfterAnonymousPlayback(
        playbackID: UUID,
        successfulClientIdentityKey: String
    ) -> Bool {
        lock.lock()
        let pending = pendingBotChecks.removeValue(forKey: playbackID)
        lock.unlock()
        guard let pending,
              pending.clientIdentityKey != successfulClientIdentityKey else {
            return false
        }
        return discardBotCheckedVisitorData(
            pending.visitorData,
            cacheKey: pending.cacheKey
        )
    }

    /// Returns the rejected client's identity key only when its cached ID is
    /// old enough to rotate. The pending check is consumed either way.
    func consumeRetryableBotCheck(playbackID: UUID) -> String? {
        lock.lock()
        let pending = pendingBotChecks.removeValue(forKey: playbackID)
        lock.unlock()
        guard let pending else {
            return nil
        }
        guard discardBotCheckedVisitorData(
            pending.visitorData,
            cacheKey: pending.cacheKey
        ) else {
            return nil
        }
        return pending.clientIdentityKey
    }

    func clearPendingBotCheck(playbackID: UUID) {
        lock.lock()
        pendingBotChecks.removeValue(forKey: playbackID)
        lock.unlock()
    }

    func discardAllVisitorData() {
        lock.lock()
        cache.removeAll()
        retryAfter.removeAll()
        pendingBotChecks.removeAll()
        let callbacks = inFlight.values.flatMap(\.completions)
        inFlight.removeAll()
        persistCacheLocked()
        lock.unlock()
        callbacks.forEach { $0(nil) }
    }
}
