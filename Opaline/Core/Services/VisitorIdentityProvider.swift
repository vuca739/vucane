import Foundation

/// Per-client Innertube visitor identities, persisted for Morphe's 30-day TTL.
final class VisitorIdentityProvider {
    private struct CacheEntry: Codable {
        let visitorData: String
        let fetchedAt: Date
    }

    private struct InFlightRequest {
        let id: UUID
        var completions: [(String?) -> Void]
    }

    private static let storageKey = "Opaline.innertube.visitorIdentityCache"
    private static let cacheLifetime: TimeInterval = 30 * 24 * 60 * 60
    private static let failureCooldown: TimeInterval = 60

    static let shared = VisitorIdentityProvider()

    private let lock = NSLock()
    private var cache: [String: CacheEntry]
    private var inFlight: [String: InFlightRequest] = [:]
    private var retryAfter: [String: Date] = [:]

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

    private static func loadCache() -> [String: CacheEntry] {
        guard
            let data = UserDefaults.standard.data(forKey: storageKey),
            let decoded = try? JSONDecoder().decode(
                [String: CacheEntry].self,
                from: data
            )
        else {
            return [:]
        }
        return decoded
    }
}

private extension VisitorIdentityProvider {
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

private extension VisitorIdentityProvider {
    func makeRequest(
        for client: PlaybackClient,
        authorization: String?
    ) -> HTTPRequest? {
        guard let url = visitorIdentityURL(for: client),
              let body = visitorIdentityBody(for: client) else {
            return nil
        }
        return HTTPRequest(
            method: .post,
            url: url,
            headers: visitorIdentityHeaders(
                for: client,
                authorization: authorization
            ),
            body: body,
            timeout: 5,
            sendsCookies: false,
            isPlayback: true
        )
    }

    func visitorIdentityURL(for client: PlaybackClient) -> URL? {
        // TVHTML5 does not support /visitor_id; Morphe uses /guide instead.
        let endpoint = client.name == "TVHTML5" ? "guide" : "visitor_id"
        let urlString = "\(AppURLs.YouTube.innertube)/\(endpoint)"
            + "?prettyPrint=false&fields=responseContext.visitorData"
        return URL(string: urlString)
    }

    func visitorIdentityBody(for client: PlaybackClient) -> Data? {
        var clientContext: [String: Any] = [
            "clientName": client.name,
            "clientVersion": client.version,
            "hl": "en-GB",
            "gl": "GB",
            "utcOffsetMinutes": 0
        ]
        if let context = client.innertubeContext["client"] as? [String: Any],
           let platform = context["platform"] {
            clientContext["platform"] = platform
        }
        let bodyObject: [String: Any] = [
            "context": [
                "client": clientContext,
                "request": ["useSsl": true],
                "user": ["lockedSafetyMode": false]
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: bodyObject)
    }

    func visitorIdentityHeaders(
        for client: PlaybackClient,
        authorization: String?
    ) -> [String: String] {
        var headers = [
            HTTPHeader.acceptLanguage: "en-GB, en;q=0.9",
            HTTPHeader.contentType: HTTPHeaderValue.contentTypeJSON,
            HTTPHeader.userAgent: client.userAgent,
            HTTPHeader.xYoutubeClientName: client.headerName,
            HTTPHeader.xYoutubeClientVersion: client.version
        ]
        if let authorization, !authorization.isEmpty {
            headers[HTTPHeader.authorization] = "Bearer \(authorization)"
        }
        return headers
    }

    func parseVisitorData(
        _ result: Result<HTTPResponse, Error>
    ) -> String? {
        switch result {
        case .failure(let error):
            AppLog.innertube(
                "visitor identity request failed: \(error.localizedDescription)"
            )
            return nil
        case .success(let response):
            guard response.status == 200 else {
                AppLog.innertube(
                    "visitor identity endpoint HTTP \(response.status)"
                )
                return nil
            }
            guard
                let object = (try? JSONSerialization.jsonObject(with: response.data))
                    as? [String: Any],
                let context = object["responseContext"] as? [String: Any],
                let value = context["visitorData"] as? String,
                !value.isEmpty
            else {
                AppLog.innertube("visitor identity response omitted visitorData")
                return nil
            }
            return value
        }
    }
}
