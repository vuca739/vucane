import Foundation

extension VisitorIdentityProvider {
    static func loadCache() -> [String: CacheEntry] {
        guard
            let data = UserDefaults.standard.data(forKey: Self.storageKey),
            let decoded = try? JSONDecoder().decode(
                [String: CacheEntry].self,
                from: data
            )
        else {
            return [:]
        }
        return decoded
    }

    func cacheKey(
        for client: PlaybackClient,
        authorization: String?
    ) -> String {
        let isSignedIn = !(authorization ?? "").isEmpty
        if client.authorization == .bearer && !isSignedIn {
            return client.visitorIdentityKey + "_SIGNED_OUT"
        }
        return client.visitorIdentityKey
    }

    func cachedVisitorData(for key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[key] else {
            return nil
        }
        guard Date().timeIntervalSince(entry.fetchedAt) < Self.cacheLifetime else {
            cache.removeValue(forKey: key)
            persistCacheLocked()
            return nil
        }
        return entry.visitorData
    }

    /// Morphe replaces a signed-out visitor ID rejected by LOGIN_REQUIRED only
    /// when that exact cached ID is at least 60 seconds old. This prevents
    /// rotating a fresh identity for every restricted video.
    @discardableResult
    func discardBotCheckedVisitorData(
        _ visitorData: String?,
        for client: PlaybackClient
    ) -> Bool {
        discardBotCheckedVisitorData(
            visitorData,
            cacheKey: cacheKey(for: client, authorization: nil)
        )
    }

    /// Returns true when this ID is already absent/replaced or has been
    /// removed; false means a newly issued ID is deliberately kept.
    @discardableResult
    func discardBotCheckedVisitorData(
        _ visitorData: String?,
        cacheKey key: String
    ) -> Bool {
        var callbacks: [(String?) -> Void] = []
        lock.lock()
        guard let entry = cache[key], entry.visitorData == visitorData else {
            lock.unlock()
            AppLog.innertube("bot-checked visitor identity already replaced for cache key")
            return true
        }

        let age = Date().timeIntervalSince(entry.fetchedAt)
        guard age >= Self.minimumVisitorAgeAfterBotCheck else {
            lock.unlock()
            AppLog.innertube("keeping recent bot-checked visitor identity")
            return false
        }

        cache.removeValue(forKey: key)
        retryAfter.removeValue(forKey: key)
        // A request started with the rejected identity may still be in flight.
        // Remove its coalescing entry so its late response cannot repopulate
        // the stale value after this eviction. finishFetch checks the request
        // UUID and will ignore that obsolete response.
        callbacks = inFlight.removeValue(forKey: key)?.completions ?? []
        persistCacheLocked()
        lock.unlock()
        callbacks.forEach { $0(nil) }
        AppLog.innertube("discarded stale bot-checked visitor identity")
        return true
    }

    func isCoolingDown(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let date = retryAfter[key] else {
            return false
        }
        if date <= Date() {
            retryAfter.removeValue(forKey: key)
            return false
        }
        return true
    }

    func beginFetch(
        for key: String,
        completion: @escaping (String?) -> Void
    ) -> UUID? {
        lock.lock()
        if var current = inFlight[key] {
            current.completions.append(completion)
            inFlight[key] = current
            lock.unlock()
            return nil
        }
        let requestID = UUID()
        inFlight[key] = InFlightRequest(
            id: requestID,
            completions: [completion]
        )
        lock.unlock()
        return requestID
    }

    func finishFetch(
        for key: String,
        requestID: UUID,
        value: String?
    ) {
        lock.lock()
        guard let current = inFlight[key], current.id == requestID else {
            lock.unlock()
            return
        }
        inFlight.removeValue(forKey: key)
        if let value, !value.isEmpty {
            cache[key] = CacheEntry(visitorData: value, fetchedAt: Date())
            retryAfter.removeValue(forKey: key)
            persistCacheLocked()
        } else {
            retryAfter[key] = Date().addingTimeInterval(Self.failureCooldown)
        }
        let callbacks = current.completions
        lock.unlock()
        callbacks.forEach { $0(value) }
    }

    @discardableResult
    func store(_ value: String, for key: String) -> Bool {
        lock.lock()
        // Innertube includes responseContext.visitorData when it has issued
        // or refreshed an identity. Match Morphe's fetched-time semantics,
        // including when YouTube reaffirms the same opaque value.
        let changed = cache[key]?.visitorData != value
        cache[key] = CacheEntry(visitorData: value, fetchedAt: Date())
        retryAfter.removeValue(forKey: key)
        // A late visitor_id endpoint response must not overwrite a newer ID
        // issued by /player. Complete those waiters with the authoritative
        // player value and remove the request UUID so its late response is ignored.
        let callbacks = changed
            ? (inFlight.removeValue(forKey: key)?.completions ?? [])
            : []
        persistCacheLocked()
        lock.unlock()
        callbacks.forEach { $0(value) }
        return changed
    }

    func discard(_ key: String) {
        lock.lock()
        cache.removeValue(forKey: key)
        retryAfter.removeValue(forKey: key)
        let callbacks = inFlight.removeValue(forKey: key)?.completions ?? []
        persistCacheLocked()
        lock.unlock()
        callbacks.forEach { $0(nil) }
    }

    func persistCacheLocked() {
        guard let data = try? JSONEncoder().encode(cache) else {
            return
        }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}
