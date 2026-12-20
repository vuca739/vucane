import Foundation

/// Mints a GVS proof-of-origin (`pot`) token bound to a content id.
protocol PoTokenProvider: AnyObject {
    /// - Parameter identifier: the content binding. For the mweb client this is
    ///   the VIDEO ID (YouTube's current experiment binds the pot to the video,
    ///   not visitorData).
    /// - Parameter client: which client's attestation the token must carry.
    ///   The stream server checks it against the client that minted the
    ///   playback URL, so a WEB token is refused on a television's stream.
    func fetchSessionToken(
        identifier: String,
        client: String,
        completion: @escaping (Result<String, Error>) -> Void
    )

    /// Drops any cached token for the binding — the next fetch mints fresh.
    /// Call when YouTube rejects a previously working token (bot-check).
    func invalidateToken(identifier: String, client: String)
}

/// Fetches the `pot` from a remote bgutil-ytdlp-pot-provider over HTTP. Replaces
/// the on-device WKWebView BotGuard mint, whose tokens GVS rejected even when
/// correctly video-id-bound (the reference BgUtils tokens were accepted).
final class RemotePoTokenService: PoTokenProvider {
    enum ProviderError: Error {
        case notConfigured
        case badResponse
        case invalidated
    }

    private struct CachedMint {
        let token: String
        let minted: Date
        let expiresAt: Date
    }

    private struct ParsedToken {
        let value: String
        let expiresAt: Date?
    }

    private struct InFlightMint {
        let generation: Int
        var waiters: [(Result<String, Error>) -> Void]
    }

    static let shared = RemotePoTokenService()
    /// GVS rejected a 50-minute-old token in the field, so cached mints go
    /// stale well before the provider's own multi-hour cache window.
    private static let tokenTTL: TimeInterval = 30 * 60
    /// Playback is concurrent (queue previews, inline cells and the active
    /// player), so keep a modest rolling cache rather than one entry per video
    /// viewed during the app's lifetime.
    private static let maxCachedTokens = 40

    private let transport: HTTPTransport
    private var cache: [String: CachedMint] = [:]
    /// Bindings whose next mint must skip the remote provider's server-side
    /// cache too. Retain this until a valid fresh token is actually stored.
    private var bypassProviderCache: Set<String> = []
    /// A generation prevents a slow response from an invalidated mint from
    /// restoring a rejected token to cache after a newer playback has started.
    private var generations: [String: Int] = [:]
    private var inFlight: [String: InFlightMint] = [:]
    private let lock = NSLock()

    init(transport: HTTPTransport = ServiceContainer.transport) {
        self.transport = transport
    }

    func fetchSessionToken(
        identifier: String,
        client: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let key = "\(client)|\(identifier)"
        if let cached = cachedToken(for: key) {
            AppLog.poToken("cache hit for \(key)")
            completion(.success(cached))
            return
        }
        guard let endpoint = AppURLs.PoTokenProvider.endpoint else {
            completion(.failure(ProviderError.notConfigured))
            return
        }
        // Joining a mint does not consume or clear the provider-cache bypass.
        guard let generation = startMint(key: key, waiter: completion) else {
            AppLog.poToken("mint already in flight for \(key)")
            return
        }
        guard let request = mintRequest(
            endpoint: endpoint, identifier: identifier, client: client
        ) else {
            finishMint(
                key: key,
                generation: generation,
                result: .failure(ProviderError.notConfigured)
            )
            return
        }
        AppLog.poToken("requesting pot for \(identifier) via \(endpoint.host ?? "")")
        transport.send(request, cancellationToken: nil) { [weak self] result in
            self?.handle(
                result: result,
                identifier: key,
                generation: generation
            )
        }
    }

    private func mintRequest(
        endpoint: URL, identifier: String, client: String
    ) -> HTTPRequest? {
        guard let body = try? JSONSerialization.data(
            withJSONObject: requestPayload(identifier: identifier, client: client)
        ) else {
            return nil
        }
        return HTTPRequest(
            method: .post,
            url: endpoint,
            headers: [HTTPHeader.contentType: HTTPHeaderValue.contentTypeJSON],
            body: body,
            timeout: 15,
            isPlayback: true
        )
    }

    private func handle(
        result: Result<HTTPResponse, Error>,
        identifier: String,
        generation: Int
    ) {
        switch result {
        case .failure(let error):
            AppLog.poToken("pot request failed: \(error.localizedDescription)")
            finishMint(
                key: identifier,
                generation: generation,
                result: .failure(error)
            )
        case .success(let response):
            guard (200..<300).contains(response.status) else {
                AppLog.poToken("pot provider HTTP \(response.status)")
                finishMint(
                    key: identifier,
                    generation: generation,
                    result: .failure(ProviderError.badResponse)
                )
                return
            }
            guard let token = parseToken(response.data, expectedBinding: Self.binding(from: identifier)),
                  !token.value.isEmpty else {
                AppLog.poToken("pot response missing, invalid, or incorrectly bound (HTTP \(response.status))")
                finishMint(
                    key: identifier,
                    generation: generation,
                    result: .failure(ProviderError.badResponse)
                )
                return
            }
            let localExpiry = Date().addingTimeInterval(Self.tokenTTL)
            let expiresAt = min(token.expiresAt ?? localExpiry, localExpiry)
            guard expiresAt > Date() else {
                AppLog.poToken("provider returned an expired pot for \(identifier)")
                finishMint(
                    key: identifier,
                    generation: generation,
                    result: .failure(ProviderError.badResponse)
                )
                return
            }
            guard storeToken(
                token.value,
                expiresAt: expiresAt,
                for: identifier,
                generation: generation
            ) else {
                // The request was invalidated while its HTTP response was in
                // flight. Its callbacks were already failed by invalidateToken.
                AppLog.poToken("ignoring stale pot response for \(identifier)")
                return
            }
            AppLog.poToken(
                "got pot for \(identifier) len=\(token.value.count) " +
                "expiresIn=\(Int(expiresAt.timeIntervalSinceNow))s"
            )
            finishMint(
                key: identifier,
                generation: generation,
                result: .success(token.value)
            )
        }
    }

    private func parseToken(
        _ data: Data,
        expectedBinding: String
    ) -> ParsedToken? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = (json["poToken"] ?? json["po_token"]) as? String,
              let decoded = SABRDelivery.decodeConfig(token),
              decoded.count >= 50 else {
            return nil
        }
        // Newer providers echo the content binding. Older compatible forks
        // may omit it, so validate when present rather than rejecting them.
        if let returnedBinding = json["contentBinding"] as? String,
           returnedBinding != expectedBinding {
            AppLog.poToken("provider returned a token for a different content binding")
            return nil
        }
        let expiry: Date?
        if let value = json["expiresAt"] as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            expiry = formatter.date(from: value)
                ?? ISO8601DateFormatter().date(from: value)
        } else if let timestamp = json["expiresAt"] as? NSNumber {
            expiry = Date(timeIntervalSince1970: timestamp.doubleValue)
        } else {
            expiry = nil
        }
        return ParsedToken(value: token, expiresAt: expiry)
    }

    /// Current BgUtil content bindings for playback tokens are the video ID.
    private static func binding(from cacheKey: String) -> String {
        guard let separator = cacheKey.firstIndex(of: "|") else {
            return cacheKey
        }
        return String(cacheKey[cacheKey.index(after: separator)...])
    }

    func invalidateToken(identifier: String, client: String) {
        let key = "\(client)|\(identifier)"
        lock.lock()
        generations[key, default: 0] += 1
        cache[key] = nil
        bypassProviderCache.insert(key)
        let waiters = inFlight.removeValue(forKey: key)?.waiters ?? []
        lock.unlock()
        // A caller waiting on a mint that was just invalidated must not receive
        // its potentially rejected token. It can start a new request instead.
        waiters.forEach { $0(.failure(ProviderError.invalidated)) }
    }

    /// `bypass_cache` asks the bgutil provider to re-mint instead of serving
    /// its own cached value. Providers predating the flag simply ignore it.
    private func requestPayload(identifier: String, client: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(client)|\(identifier)"
        var payload: [String: Any] = ["content_binding": identifier, "client": client]
        if bypassProviderCache.contains(key) {
            payload["bypass_cache"] = true
        }
        return payload
    }

    private func cachedToken(for identifier: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[identifier] else {
            // A cold app cache cannot know how old the provider's server-side
            // entry is. Force a fresh mint rather than accepting an opaque
            // multi-hour token from a previous app process.
            bypassProviderCache.insert(identifier)
            return nil
        }
        guard entry.expiresAt > Date() else {
            cache.removeValue(forKey: identifier)
            // The provider has its own longer cache (often hours). Expiring
            // only the iOS cache would otherwise fetch the same stale token.
            bypassProviderCache.insert(identifier)
            return nil
        }
        return entry.token
    }

    @discardableResult
    private func storeToken(
        _ token: String,
        expiresAt: Date,
        for identifier: String,
        generation: Int
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generations[identifier, default: 0] == generation,
              inFlight[identifier]?.generation == generation else {
            return false
        }
        let now = Date()
        cache = cache.filter { $0.value.expiresAt > now }
        if cache[identifier] == nil, cache.count >= Self.maxCachedTokens,
           let oldest = cache.min(by: {
               $0.value.minted < $1.value.minted
           })?.key {
            cache.removeValue(forKey: oldest)
        }
        cache[identifier] = CachedMint(token: token, minted: now, expiresAt: expiresAt)
        bypassProviderCache.remove(identifier)
        return true
    }

    /// Registers a waiter. The owner receives the active generation and sends
    /// the request; joined callers wait for that generation's result.
    private func startMint(
        key: String,
        waiter: @escaping (Result<String, Error>) -> Void
    ) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        let generation = generations[key, default: 0]
        if var current = inFlight[key], current.generation == generation {
            current.waiters.append(waiter)
            inFlight[key] = current
            return nil
        }
        inFlight[key] = InFlightMint(
            generation: generation,
            waiters: [waiter]
        )
        return generation
    }

    /// Answers everyone who waited on this exact mint generation. A response
    /// from a superseded generation cannot complete a newer request.
    private func finishMint(
        key: String,
        generation: Int,
        result: Result<String, Error>
    ) {
        lock.lock()
        guard let current = inFlight[key],
              current.generation == generation else {
            lock.unlock()
            return
        }
        inFlight.removeValue(forKey: key)
        let waiters = current.waiters
        lock.unlock()
        waiters.forEach { $0(result) }
    }
}
