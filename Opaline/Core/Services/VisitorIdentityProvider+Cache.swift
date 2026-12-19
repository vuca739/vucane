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

    func store(_ value: String, for key: String) {
        lock.lock()
        cache[key] = CacheEntry(visitorData: value, fetchedAt: Date())
        retryAfter.removeValue(forKey: key)
        persistCacheLocked()
        lock.unlock()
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
