import Foundation

/// Per-client Innertube visitor identities. Morphe keeps a separate 30-day
/// identity for each client profile and uses /guide for TV clients.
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

    static let shared = VisitorIdentityProvider()

    private let lock = NSLock()
    private var cache: [String: CacheEntry]
    private var inFlight: [String: InFlightRequest] = [:]

    private init() {
        cache = Self.loadCache()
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

    func fetchVisitorData(
        for client: PlaybackClient,
        completion: @escaping (String?) -> Void
    ) {
        let key = client.visitorIdentityKey
        if let cached = cachedVisitorData(for: key) {
            completion(cached)
            return
        }
        guard let requestID = beginFetch(for: key, completion: completion) else {
            return
        }
        guard let request = makeRequest(for: client) else {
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

    func updateVisitorData(_ value: String?, for client: PlaybackClient) {
        guard let value, !value.isEmpty else {
            return
        }
        store(value, for: client.visitorIdentityKey)
    }

    func discardVisitorData(for client: PlaybackClient) {
        discard(for: client.visitorIdentityKey)
    }

    func discardAllVisitorData() {
        lock.lock()
        cache.removeAll()
        let callbacks = inFlight.values.flatMap(\.completions)
        inFlight.removeAll()
        persistCacheLocked()
        lock.unlock()
        callbacks.forEach { $0(nil) }
    }

    private func cachedVisitorData(for key: String) -> String? {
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

    private func beginFetch(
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

    private func finishFetch(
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
            persistCacheLocked()
        }
        let callbacks = current.completions
        lock.unlock()
        callbacks.forEach { $0(value) }
    }

    private func store(_ value: String, for key: String) {
        lock.lock()
        cache[key] = CacheEntry(visitorData: value, fetchedAt: Date())
        persistCacheLocked()
        lock.unlock()
    }

    private func discard(for key: String) {
        lock.lock()
        cache.removeValue(forKey: key)
        let callbacks = inFlight.removeValue(forKey: key)?.completions ?? []
        persistCacheLocked()
        lock.unlock()
        callbacks.forEach { $0(nil) }
    }

    private func makeRequest(for client: PlaybackClient) -> HTTPRequest? {
        guard let url = visitorIdentityURL(for: client),
              let body = visitorIdentityBody(for: client) else {
            return nil
        }
        return HTTPRequest(
            method: .post,
            url: url,
            headers: visitorIdentityHeaders(for: client),
            body: body,
            timeout: 5,
            sendsCookies: false,
            isPlayback: true
        )
    }

    private func visitorIdentityURL(for client: PlaybackClient) -> URL? {
        let endpoint = client.name == "TVHTML5" ? "guide" : "visitor_id"
        let urlString = "\(AppURLs.YouTube.innertube)/\(endpoint)"
            + "?prettyPrint=false&fields=responseContext.visitorData"
        return URL(string: urlString)
    }

    private func visitorIdentityBody(for client: PlaybackClient) -> Data? {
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

    private func visitorIdentityHeaders(
        for client: PlaybackClient
    ) -> [String: String] {
        [
            HTTPHeader.acceptLanguage: "en-GB, en;q=0.9",
            HTTPHeader.contentType: HTTPHeaderValue.contentTypeJSON,
            HTTPHeader.userAgent: client.userAgent,
            HTTPHeader.xYoutubeClientName: client.headerName,
            HTTPHeader.xYoutubeClientVersion: client.version
        ]
    }

    private func parseVisitorData(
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

    private func persistCacheLocked() {
        guard let data = try? JSONEncoder().encode(cache) else {
            return
        }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }


}
