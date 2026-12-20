import Foundation

/// One segment as the client asks for it.
struct SABRSegmentRequest {
    let format: SabrFormatInfo
    /// The other stream, named so the server can be told not to send it.
    let other: SabrFormatInfo
    /// Segment number, counting from 1 as SABR does.
    let sequence: Int
    /// Where the segment starts in the video, which is where the server is
    /// asked to stream from. A seek is nothing more than a different value
    /// here — there is no separate seek request in this protocol.
    let timeMs: Int
    /// Init segments name a byte range of the opening; media segments take
    /// whatever the server sends for the sequence.
    let initRange: Int?

    var isInit: Bool { initRange != nil }
}

/// Fetches SABR media one segment at a time.
///
/// Each player segment request becomes one `VideoPlaybackAbrRequest`.
/// The response is read until that segment is complete; the rest is dropped.
/// Each request states its own playback position.
///
/// What persists between requests is only what the server needs to keep the
/// session coherent: the last segment seen per format, the playback cookie and
/// the backoff it asked for.
final class SABRFetcher {
    /// Request state is captured under one lock.
    private struct RequestState {
        let number: Int
        let held: SABRBufferedRange?
        let cookie: Data?
        let sabrContexts: SABRContextSnapshot
        let timeout: TimeInterval
        let ustreamerConfig: Data
        let requestURL: URL
        let identity: SABRIdentity
        let websiteSessionID: UUID?
        let sessionGeneration: Int
    }

    private let transport: HTTPTransport
    var url: URL
    var redirectedURL: URL?
    var ustreamerConfig: Data
    var reloadHandler: ((String, @escaping (Result<(URL, Data, SABRIdentity), Error>) -> Void) -> Void)?
    var expectedVideoId: String?
    /// Callbacks carry the website-session identity captured when each request started.
    var sessionFailureHandler: ((UUID?) -> Void)?
    var streamProtectionStatusHandler: ((UUID?, Int) -> Void)?
    private var websiteSessionID: UUID?
    private var identity: SABRIdentity
    static let attestationRefreshToken = "__opaline_refresh_attestation__"
    static let adRuleRetryToken = "__opaline_retry_ad_rule__"

    /// Guards everything below; requests run concurrently, one per segment,
    /// and audio and video are routinely in flight together.
    let lock = NSLock()
    var lastSegment: [Int: SABRBufferedRange] = [:]
    private var lastRequestedMs: [Int: Int] = [:]
    private var playbackCookie: Data?
    let contextStore = SABRContextStore()
    private var backoffUntil = Date.distantPast
    private var requestNumber = 0
    private var requestTimeout: TimeInterval = 20
    private var stopped = false
    private var sessionGeneration = 0
    /// Morphe tracks protection status across audio/video responses for one stream.
    private var lastStreamProtectionStatus: Int?
    private var adsInSession = false
    private struct ReloadBatch {
        let id: UUID
        let token: String
        var completions: [(Result<(URL, Data, SABRIdentity), Error>) -> Void]
    }

    private var activeReload: ReloadBatch?
    private var queuedReloads: [ReloadBatch] = []
    private struct InFlightRequest {
        let cancellation: CancellationToken
        let completion: (Result<Data, Error>) -> Void
    }
    private var inFlight: [UUID: InFlightRequest] = [:]
    private struct DelayedFetch {
        let work: DispatchWorkItem
        let completion: (Result<Data, Error>) -> Void
    }
    private var delayedFetches: [UUID: DelayedFetch] = [:]

    init(
        transport: HTTPTransport,
        url: URL,
        ustreamerConfig: Data,
        identity: SABRIdentity,
        websiteSessionID: UUID? = nil
    ) {
        self.transport = transport
        self.url = url
        self.ustreamerConfig = ustreamerConfig
        self.identity = identity
        self.websiteSessionID = websiteSessionID
    }

    /// A successful player reload may replace the website page-bound session.
    /// Requests already in flight retain the ID they captured in RequestState.
    func updateWebsiteSessionID(_ sessionID: UUID?) {
        lock.lock()
        if websiteSessionID != sessionID {
            // A replacement page starts a new protection-status lifecycle.
            // Do not carry the old page's status or ad wait into its session.
            lastStreamProtectionStatus = nil
            adsInSession = false
        }
        websiteSessionID = sessionID
        lock.unlock()
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func isCurrentSession(_ generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessionGeneration == generation && !stopped
    }

    func stop() {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        stopped = true
        let pending = Array(inFlight.values)
        inFlight.removeAll()
        let delayed = Array(delayedFetches.values)
        delayedFetches.removeAll()
        let reloadCompletions = (activeReload?.completions ?? [])
            + queuedReloads.flatMap(\.completions)
        activeReload = nil
        queuedReloads.removeAll()
        lock.unlock()
        // Cancel network tasks and release any local-server request waiting
        // for a segment. URLSession cancellation itself intentionally
        // suppresses its completion callback.
        for request in pending {
            request.cancellation.cancel()
            request.completion(.failure(SABRError.stalled))
        }
        for fetch in delayed {
            fetch.work.cancel()
            fetch.completion(.failure(SABRError.stalled))
        }
        reloadCompletions.forEach { $0(.failure(SABRError.stalled)) }
    }

    /// Coalesces identical part-46 directives, while serializing different
    /// tokens. A response for one token must never satisfy another token's
    /// reload request.
    func reloadSession(
        token: String,
        completion: @escaping (Result<(URL, Data, SABRIdentity), Error>) -> Void
    ) {
        lock.lock()
        if var active = activeReload, active.token == token {
            active.completions.append(completion)
            activeReload = active
            lock.unlock()
            return
        }
        if var queued = queuedReloads.last, queued.token == token {
            queued.completions.append(completion)
            queuedReloads[queuedReloads.count - 1] = queued
            lock.unlock()
            return
        }
        let batch = ReloadBatch(id: UUID(), token: token, completions: [completion])
        let shouldStart = activeReload == nil
        if shouldStart {
            activeReload = batch
        } else {
            queuedReloads.append(batch)
        }
        lock.unlock()

        if shouldStart {
            performReload(batch)
        }
    }

    private func performReload(_ batch: ReloadBatch) {
        guard !isStopped, let handler = reloadHandler else {
            finishReload(
                batch,
                result: .failure(SABRError.server(
                    "SABR player reload handler unavailable or session stopped"
                ))
            )
            return
        }

        handler(batch.token) { [weak self] result in
            guard let self else { return }
            guard !self.isStopped else {
                self.finishReload(batch, result: .failure(SABRError.stalled))
                return
            }
            if case .success(let session) = result {
                self.lock.lock()
                self.url = session.0
                self.redirectedURL = nil
                self.ustreamerConfig = session.1
                self.identity = session.2
                self.lastSegment.removeAll()
                self.lastRequestedMs.removeAll()
                self.playbackCookie = nil
                self.backoffUntil = .distantPast
                self.requestTimeout = 20
                self.sessionGeneration += 1
                self.contextStore.reset()
                self.lock.unlock()
            }
            self.finishReload(batch, result: result)
        }
    }

    private func finishReload(
        _ batch: ReloadBatch,
        result: Result<(URL, Data, SABRIdentity), Error>
    ) {
        lock.lock()
        // Ignore a late completion from a batch that is no longer active.
        guard activeReload?.id == batch.id else {
            lock.unlock()
            return
        }
        let completions = activeReload?.completions ?? batch.completions
        activeReload = queuedReloads.isEmpty ? nil : queuedReloads.removeFirst()
        let next = activeReload
        lock.unlock()

        completions.forEach { $0(result) }
        if let next {
            performReload(next)
        }
    }

    /// The bytes of one segment, or an error. Runs one POST; the response is
    /// abandoned as soon as the segment is complete.
    func fetch(
        _ request: SABRSegmentRequest,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        fetch(request, protectionRetryCount: 0, redirectCount: 0, reloadRetryCount: 0, transientRetryCount: 0, completion: completion)
    }

    func fetch(
        _ request: SABRSegmentRequest,
        protectionRetryCount: Int,
        redirectCount: Int = 0,
        reloadRetryCount: Int = 0,
        transientRetryCount: Int = 0,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        lock.lock()
        let stopped = self.stopped
        let wait = backoffUntil.timeIntervalSinceNow
        lock.unlock()
        guard !stopped else {
            completion(.failure(SABRError.stalled))
            return
        }
        guard wait <= 0 else {
            // Keep delayed work cancellable too: retiring a session must not
            // leave a local-server request waiting behind a long backoff.
            let id = UUID()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.takeDelayedFetch(id) else { return }
                self.fetch(
                    request,
                    protectionRetryCount: protectionRetryCount,
                    redirectCount: redirectCount,
                    reloadRetryCount: reloadRetryCount,
                    transientRetryCount: transientRetryCount,
                    completion: completion
                )
            }
            lock.lock()
            guard !self.stopped else {
                lock.unlock()
                completion(.failure(SABRError.stalled))
                return
            }
            delayedFetches[id] = DelayedFetch(work: work, completion: completion)
            lock.unlock()
            DispatchQueue.global(qos: .userInitiated)
                .asyncAfter(deadline: .now() + wait, execute: work)
            return
        }
        send(
            request,
            protectionRetryCount: protectionRetryCount,
            redirectCount: redirectCount,
            reloadRetryCount: reloadRetryCount,
            transientRetryCount: transientRetryCount,
            completion: completion
        )
    }

    private func send(
        _ request: SABRSegmentRequest,
        protectionRetryCount: Int,
        redirectCount: Int,
        reloadRetryCount: Int,
        transientRetryCount: Int,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        let collector = SABRSegmentCollector(request: request, expectedVideoId: expectedVideoId)
        let started = Date()
        let requestState = httpRequest(for: request)
        let requestID = UUID()
        let cancellation = CancellationToken()
        lock.lock()
        guard !stopped else {
            lock.unlock()
            completion(.failure(SABRError.stalled))
            return
        }
        inFlight[requestID] = InFlightRequest(
            cancellation: cancellation,
            completion: completion
        )
        lock.unlock()

        transport.stream(requestState.request, cancellationToken: cancellation) { [weak self] chunk in
            guard let self else { return false }
            self.consume(chunk, with: collector)
            // Stop when the requested segment is whole or its session ends.
            return !collector.isDone && !self.isStopped
        } completion: { [weak self] result in
            // A clean EOF can complete a segment even when the server omitted
            // MEDIA_END. Do not accept partial bytes after a transport error.
            if case .success = result {
                collector.finishResponse()
            }
            guard let self, self.takeInFlight(requestID) else { return }
            self.finish(
                result,
                collector: collector,
                context: SABRFinishContext(
                    started: started,
                    protectionRetryCount: protectionRetryCount,
                    redirectCount: redirectCount,
                    reloadRetryCount: reloadRetryCount,
                    transientRetryCount: transientRetryCount,
                    websiteSessionID: requestState.websiteSessionID,
                    sessionGeneration: requestState.sessionGeneration
                ),
                completion: completion
            )
        }
    }

    /// Schedules an attestation retry as cancellable session work. Retiring the
    /// fetcher completes this waiter immediately instead of leaving a detached
    /// timer alive until its deadline.
    func fetchAfter(
        _ request: SABRSegmentRequest,
        delay: TimeInterval,
        protectionRetryCount: Int,
        reloadRetryCount: Int,
        transientRetryCount: Int = 0,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        guard delay > 0 else {
            fetch(request, protectionRetryCount: protectionRetryCount,
                  reloadRetryCount: reloadRetryCount, completion: completion)
            return
        }
        let id = UUID()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.takeDelayedFetch(id) else { return }
            self.fetch(request, protectionRetryCount: protectionRetryCount,
                       reloadRetryCount: reloadRetryCount,
                       transientRetryCount: transientRetryCount, completion: completion)
        }
        lock.lock()
        guard !stopped else {
            lock.unlock()
            completion(.failure(SABRError.stalled))
            return
        }
        delayedFetches[id] = DelayedFetch(work: work, completion: completion)
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated)
            .asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func takeDelayedFetch(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return delayedFetches.removeValue(forKey: id) != nil
    }

    private func takeInFlight(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlight.removeValue(forKey: id) != nil
    }

    /// A refusal never reaches the SABR protocol: googlevideo rejected the URL
    /// itself. Not logged with the URL — that carries the po token — but its
    /// answer names what it disliked and is worth having.
    func refusal(_ response: HTTPResponse, label: String) -> Error {
        let reason = String(data: response.data.prefix(200), encoding: .utf8) ?? ""
        AppLog.hls(
            "sabr \(label): HTTP \(response.status)"
                + (reason.isEmpty ? "" : " — \(reason)")
        )
        return SABRError.server("HTTP \(response.status)")
    }

    private func consume(_ chunk: Data, with collector: SABRSegmentCollector) {
        guard !collector.isDone else {
            return
        }
        collector.append(chunk)
    }

    /// Applies all response-owned session state atomically against the
    /// generation that issued the request. A late response must not overwrite
    /// the contexts or pacing of a freshly reloaded player session.
    func applyResponseState(
        policy: SABRPolicy?,
        noDataTimeoutMs: Int?,
        contextParts: [SABRContextPart],
        sessionGeneration expectedGeneration: Int
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, sessionGeneration == expectedGeneration else {
            return false
        }
        if let policy {
            // Morphe treats a positive pre-status backoff as the server waiting
            // for ads in this website session, rather than a normal segment delay.
            if policy.backoffMs > 0, lastStreamProtectionStatus == nil, !adsInSession {
                adsInSession = true
                AppLog.hls("sabr website session: server is waiting for session ads")
            }
            if let cookie = policy.playbackCookie {
                playbackCookie = cookie
            }
            if policy.backoffMs > 0 {
                let boundedBackoffMs = min(policy.backoffMs, 60_000)
                backoffUntil = Date().addingTimeInterval(Double(boundedBackoffMs) / 1_000)
                AppLog.hls("sabr backoff \(boundedBackoffMs)ms (server \(policy.backoffMs)ms)")
            }
        }
        if let timeoutMs = noDataTimeoutMs, timeoutMs > 0 {
            requestTimeout = Double(min(max(timeoutMs, 1_000), 60_000)) / 1_000
        }
        contextStore.apply(contextParts)
        return true
    }

    /// Records protection status across both media tracks. Morphe rejects an
    /// initial pending status even when the response also carries ad backoff;
    /// backoff delays the next request but does not attest the page-bound session.
    func recordStreamProtectionStatus(
        _ status: Int,
        sessionGeneration expectedGeneration: Int
    ) -> (isInitialPending: Bool, shouldFailInitialPending: Bool, accepted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, sessionGeneration == expectedGeneration else {
            return (false, false, false)
        }
        let isInitialPending = lastStreamProtectionStatus == nil && status == 2
        let shouldFailInitialPending = isInitialPending
        lastStreamProtectionStatus = status
        return (isInitialPending, shouldFailInitialPending, true)
    }

    func recordDeliveredRange(
        _ range: SABRBufferedRange,
        sessionGeneration expectedGeneration: Int
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, sessionGeneration == expectedGeneration else {
            return false
        }
        lastSegment[range.format.itag] = range
        return true
    }

    private func stateFor(_ request: SABRSegmentRequest) -> RequestState {
        lock.lock()
        defer { lock.unlock() }
        requestNumber += 1
        let itag = request.format.itag
        // A request behind the last one is the player having moved back, and
        // what was last received no longer describes where it is. googlevideo's
        // adapter drops the same state on the same condition.
        if request.timeMs < lastRequestedMs[itag] ?? 0 {
            lastSegment[itag] = nil
        }
        lastRequestedMs[itag] = request.timeMs
        return RequestState(
            number: requestNumber,
            held: lastSegment[itag],
            cookie: playbackCookie,
            sabrContexts: contextStore.snapshot(),
            timeout: requestTimeout,
            ustreamerConfig: ustreamerConfig,
            requestURL: redirectedURL ?? url,
            identity: identity,
            websiteSessionID: websiteSessionID,
            sessionGeneration: sessionGeneration
        )
    }

    private func httpRequest(for request: SABRSegmentRequest) -> (request: HTTPRequest, websiteSessionID: UUID?, sessionGeneration: Int) {
        let state = stateFor(request)
        var headers = state.identity.streamHeadersOverride
            ?? state.identity.client.streamHeaders(visitorData: state.identity.visitorData)
        headers[HTTPHeader.contentType] = "application/x-protobuf"
        let httpRequest = HTTPRequest(
            method: .post,
            // The streaming URL always carries a query, so appending is safe.
            url: URL(string: "\(state.requestURL.absoluteString)&rn=\(state.number)") ?? state.requestURL,
            headers: headers,
            body: SABRRequest.segment(
                ustreamerConfig: state.ustreamerConfig,
                state: SABRRequest.Fetch(
                    format: request.format,
                    other: request.other,
                    held: state.held,
                    isInit: request.isInit,
                    playerMs: request.timeMs,
                    playbackCookie: state.cookie,
                    sabrContexts: state.sabrContexts
                ),
                identity: state.identity
            ),
            // One segment is seconds of media; a request still running after
            // this is one the player gave up on long ago.
            timeout: state.timeout,
            // Anonymous: cookies were tried on device and changed nothing.
            sendsCookies: false,
            isPlayback: true
        )
        return (httpRequest, state.websiteSessionID, state.sessionGeneration)
    }
}
