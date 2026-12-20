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

private struct SABRRetryState {
    let protectionRetryCount: Int
    let redirectCount: Int
    let seekRetryCount: Int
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
    static let attestationRefreshToken = "__opaline_refresh_attestation__"
    /// Request state is captured under one lock.
    private struct RequestState {
        let number: Int
        let held: SABRBufferedRange?
        let cookie: Data?
        let sabrContexts: SABRContextSnapshot
        let timeout: TimeInterval
    }

    private let transport: HTTPTransport
    var url: URL
    var redirectedURL: URL?
    var ustreamerConfig: Data
    var identity: SABRIdentity
    var reloadHandler: ((String, @escaping (Result<(URL, Data, SABRIdentity), Error>) -> Void) -> Void)?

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

    init(
        transport: HTTPTransport,
        url: URL,
        ustreamerConfig: Data,
        identity: SABRIdentity
    ) {
        self.transport = transport
        self.url = url
        self.ustreamerConfig = ustreamerConfig
        self.identity = identity
    }

    func reloadSession(
        token: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard let handler = reloadHandler else {
            completion(.failure(SABRError.server("SABR player reload handler unavailable")))
            return
        }
        handler(token) { [weak self] result in
            guard let self else {
                completion(.failure(SABRError.stalled))
                return
            }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let session):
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
                self.contextStore.reset()
                self.lock.unlock()
                completion(.success(()))
            }
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    /// The bytes of one segment, or an error. Runs one POST; the response is
    /// abandoned as soon as the segment is complete.
    func fetch(
        _ request: SABRSegmentRequest,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        fetch(
            request,
            protectionRetryCount: 0,
            redirectCount: 0,
            seekRetryCount: 0,
            completion: completion
        )
    }

    func fetch(
        _ request: SABRSegmentRequest,
        protectionRetryCount: Int,
        redirectCount: Int = 0,
        seekRetryCount: Int = 0,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        let (stopped, wait) = fetchGateState()
        guard !stopped else {
            completion(.failure(SABRError.stalled))
            return
        }
        guard wait <= 0 else {
            // The server asked for a pause; honouring it is cheaper than being
            // told again.
            retryAfterBackoff(
                request,
                wait: wait,
                retryState: SABRRetryState(
                    protectionRetryCount: protectionRetryCount,
                    redirectCount: redirectCount,
                    seekRetryCount: seekRetryCount
                ),
                completion: completion
            )
            return
        }
        send(
            request,
            context: SABRFinishContext(
                started: Date(),
                protectionRetryCount: protectionRetryCount,
                redirectCount: redirectCount,
                seekRetryCount: seekRetryCount
            ),
            completion: completion
        )
    }

    private func fetchGateState() -> (stopped: Bool, wait: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        return (self.stopped, backoffUntil.timeIntervalSinceNow)
    }

    private func send(
        _ request: SABRSegmentRequest,
        context: SABRFinishContext,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        let collector = SABRSegmentCollector(request: request)
        let request = httpRequest(for: request)
        transport.stream(request, cancellationToken: nil) { [weak self] chunk in
            self?.consume(chunk, with: collector)
            // Stop the moment the segment is whole: the rest of the response is
            // the stream running on past what this request was about.
            return !collector.isDone
        } completion: { [weak self] result in
            self?.finish(
                result,
                collector: collector,
                context: context,
                completion: completion
            )
        }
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

    func apply(_ policy: SABRPolicy?) {
        guard let policy else {
            return
        }
        lock.lock()
        if let cookie = policy.playbackCookie {
            playbackCookie = cookie
        }
        if policy.backoffMs > 0 {
            backoffUntil = Date().addingTimeInterval(Double(policy.backoffMs) / 1_000)
            AppLog.hls("sabr backoff \(policy.backoffMs)ms")
        }
        lock.unlock()
    }

    func applyNoDataTimeout(_ timeoutMs: Int?) {
        guard let timeoutMs, timeoutMs > 0 else {
            return
        }
        lock.lock()
        requestTimeout = Double(min(max(timeoutMs, 1_000), 60_000)) / 1_000
        lock.unlock()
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
            timeout: requestTimeout
        )
    }

    private func httpRequest(for request: SABRSegmentRequest) -> HTTPRequest {
        let state = stateFor(request)
        lock.lock()
        let requestURL = redirectedURL ?? url
        lock.unlock()
        lock.lock()
        let currentIdentity = identity
        let currentConfig = ustreamerConfig
        lock.unlock()
        var headers = currentIdentity.client.streamHeaders(visitorData: currentIdentity.visitorData)
        headers[HTTPHeader.contentType] = "application/x-protobuf"
        return HTTPRequest(
            method: .post,
            // The streaming URL always carries a query, so appending is safe.
            url: URL(string: "\(requestURL.absoluteString)&rn=\(state.number)") ?? requestURL,
            headers: headers,
            body: SABRRequest.segment(
                ustreamerConfig: currentConfig,
                state: SABRRequest.Fetch(
                    format: request.format,
                    other: request.other,
                    held: state.held,
                    isInit: request.isInit,
                    playerMs: request.timeMs,
                    playbackCookie: state.cookie,
                    sabrContexts: state.sabrContexts
                ),
                identity: currentIdentity
            ),
            // One segment is seconds of media; a request still running after
            // this is one the player gave up on long ago.
            timeout: state.timeout,
            // Anonymous: cookies were tried on device and changed nothing.
            sendsCookies: false,
            isPlayback: true
        )
    }
}

private extension SABRFetcher {
    func retryAfterBackoff(
        _ request: SABRSegmentRequest,
        wait: TimeInterval,
        retryState: SABRRetryState,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated)
            .asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.fetch(
                    request,
                    protectionRetryCount: retryState.protectionRetryCount,
                    redirectCount: retryState.redirectCount,
                    seekRetryCount: retryState.seekRetryCount,
                    completion: completion
                )
            }
    }
}
