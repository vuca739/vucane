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

    static let storageKey = "Opaline.innertube.visitorIdentityCache"
    static let cacheLifetime: TimeInterval = 30 * 24 * 60 * 60
    static let minimumVisitorAgeAfterBotCheck: TimeInterval = 60
    static let failureCooldown: TimeInterval = 60
    static let shared = VisitorIdentityProvider()

    let lock = NSLock()
    var cache: [String: CacheEntry]
    var inFlight: [String: InFlightRequest] = [:]
    var retryAfter: [String: Date] = [:]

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

    func updateVisitorData(
        _ value: String?,
        for client: PlaybackClient,
        authorization: String?
    ) {
        guard let value, !value.isEmpty else {
            return
        }
        store(value, for: cacheKey(for: client, authorization: authorization))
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

    func discardAllVisitorData() {
        lock.lock()
        cache.removeAll()
        retryAfter.removeAll()
        let callbacks = inFlight.values.flatMap(\.completions)
        inFlight.removeAll()
        persistCacheLocked()
        lock.unlock()
        callbacks.forEach { $0(nil) }
    }
}
