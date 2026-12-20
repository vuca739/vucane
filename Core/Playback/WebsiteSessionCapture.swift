import Foundation
import UIKit
import WebKit

struct WebsiteSessionSnapshot {
    /// Unique identity for this page-bound attestation session. A video ID alone
    /// is insufficient because YouTube can retire and recapture the same video.
    let sessionID: UUID
    let videoId: String
    /// MWEB ad-rule index used by the page that made this session (4 means no rule).
    let adRuleIndex: Int
    let streamURL: URL
    let ustreamerConfig: Data
    let clientInfo: Data
    let poToken: Data
    let visitorData: String?
    let userAgent: String
    let clientVersion: String
    let cookieHeader: String?
    let origin: String
    let referer: String

    func streamHeaders(for client: PlaybackClient) -> [String: String] {
        var headers = client.streamHeaders(visitorData: visitorData)
        headers["User-Agent"] = userAgent
        headers["X-YouTube-Client-Name"] = "2"
        headers["X-YouTube-Client-Version"] = clientVersion
        headers["Origin"] = origin
        headers["Referer"] = referer
        if let cookieHeader, !cookieHeader.isEmpty {
            headers["Cookie"] = cookieHeader
        }
        return headers
    }
}

final class WebsiteSessionCapture: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKHTTPCookieStoreObserver {
    static let shared = WebsiteSessionCapture()
    private static let handlerName = "opalineWebsiteSession"
    private static let origin = "https://m.youtube.com"
    private static let minimumPoTokenBytes = 50
    private static let mobileAdRuleCount = 4
    private static let sessionTTL: TimeInterval = 25 * 60
    /// One deadline covers all page attempts, as in Morphe; retries do not reset it.
    private static let captureTimeout: TimeInterval = 12
    private static let maximumPageAttempts = 3
    /// Unattested hidden pages are closed after five idle minutes.
    private static let idleUnattestedPageTTL: TimeInterval = 5 * 60

    /// Native WebKit filtering for the hidden MWEB attestation page.
    /// Deliberately limited to images and fonts: blocking scripts, stylesheets,
    /// XHR/fetch or media can break BotGuard and the page-bound SABR handshake.
    private static let mwebResourceRules = """
    [
      {
        "trigger": {
          "url-filter": ".*",
          "if-domain": [
            "youtube.com", "www.youtube.com", "m.youtube.com",
            "i.ytimg.com", "yt3.ggpht.com", "yt3.googleusercontent.com",
            "fonts.googleapis.com", "fonts.gstatic.com",
            "doubleclick.net", "googlesyndication.com", "googleadservices.com"
          ],
          "resource-type": ["image", "font"]
        },
        "action": { "type": "block" }
      }
    ]
    """

    private struct CachedSession {
        let value: WebsiteSessionSnapshot
        let created: Date
    }

    private let cacheLock = NSLock()
    private var cache: [String: CachedSession] = [:]
    /// Morphe remembers the last MWEB ad rule accepted by the stream server.
    /// All MWEB pages use the same client, so a server-accepted ad rule is shared by both workers.
    private static let adRuleLock = NSLock()
    private static var preferredAdRuleIndex = 0

    private func currentAdRuleIndex() -> Int {
        Self.adRuleLock.lock()
        defer { Self.adRuleLock.unlock() }
        return Self.preferredAdRuleIndex
    }
    /// Timestamped UMP protection state, scoped to the captured video session.
    private struct StreamProtectionState {
        let sessionID: UUID
        let status: Int
        let updatedAt: Date
    }
    private var streamProtectionStates: [String: StreamProtectionState] = [:]
    private static let attestationPendingTTL: TimeInterval = 30
    private var queue: [String] = []
    private var queuedWaiters: [String: [(Result<WebsiteSessionSnapshot, Error>) -> Void]] = [:]
    private var activeVideoID: String?
    /// Video currently loaded in the retained page while no capture is active.
    private var retainedPageVideoID: String?
    private var activeWaiters: [(Result<WebsiteSessionSnapshot, Error>) -> Void] = []
    private var webView: WKWebView?
    private weak var observedCookieStore: WKHTTPCookieStore?
    /// Orders asynchronous cookie-store reads so an older callback cannot
    /// replace a newer cookie snapshot after WebKit rotates credentials twice.
    private var cookieSnapshotGeneration = 0
    private var generation = 0
    private var playerWatchdogAttempts = 0
    private var adShownForActiveVideo = false
    /// A rejected session marks its owning page for retirement when its active load finishes.
    private var retirePageAfterActiveCapture = false
    private var activePageAttempt = 0
    private var capturedGeneration: Int?
    private var activeCaptureStartedAt: Date?
    private var pageAttested = false
    private var idlePageCloseWorkItem: DispatchWorkItem?

    /// Morphe permits two independent website pages. Each worker owns one WKWebView,
    /// its queue, cache and page generation, preventing simultaneous captures from
    /// overwriting one another's JavaScript bridge state.
    private var isPoolWorker = false
    private let poolLock = NSLock()
    private var storedPageWorkers: [WebsiteSessionCapture]?
    private var nextPoolWorkerIndex = 0

    private override init() { super.init() }

    /// Lazy creation is guarded because the coordinator's cache lookup can run
    /// on a playback queue while fetch routing is dispatched to the main queue.
    private func poolWorkers() -> [WebsiteSessionCapture] {
        poolLock.lock()
        defer { poolLock.unlock() }
        if let storedPageWorkers {
            return storedPageWorkers
        }
        let workers = [
            WebsiteSessionCapture(poolWorker: true),
            WebsiteSessionCapture(poolWorker: true)
        ]
        storedPageWorkers = workers
        return workers
    }

    private convenience init(poolWorker: Bool) {
        self.init()
        isPoolWorker = poolWorker
    }

    private func pageWorker(for videoId: String) -> WebsiteSessionCapture {
        let workers = poolWorkers()
        if let existing = workers.first(where: { $0.owns(videoId: videoId) }) {
            return existing
        }
        let index = workers.indices.min { lhs, rhs in
            let left = workers[lhs].pendingCaptureCount
            let right = workers[rhs].pendingCaptureCount
            if left == right {
                return lhs == nextPoolWorkerIndex
            }
            return left < right
        } ?? 0
        nextPoolWorkerIndex = (index + 1) % workers.count
        return workers[index]
    }

    private var pendingCaptureCount: Int {
        (activeVideoID == nil ? 0 : 1) + queue.count
    }

    private func owns(videoId: String) -> Bool {
        guard isPoolWorker else { return false }
        if activeVideoID == videoId || retainedPageVideoID == videoId
            || queuedWaiters[videoId] != nil {
            return true
        }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cache[videoId] != nil
    }

    private func ownsRetainedPage(videoId: String) -> Bool {
        isPoolWorker && retainedPageVideoID == videoId
    }

    private func owns(sessionID: UUID, videoId: String) -> Bool {
        guard isPoolWorker else { return false }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cache[videoId]?.value.sessionID == sessionID
    }

    func start(videoId: String) { fetch(videoId: videoId) { _ in } }

    /// Starts BotGuard before the first playback, as the official website does.
    func warmUp() { start(videoId: "jNQXAC9IVRw") }

    func cachedSession(for videoId: String) -> WebsiteSessionSnapshot? {
        if !isPoolWorker {
            for worker in poolWorkers() {
                if let session = worker.cachedSession(for: videoId) {
                    return session
                }
            }
            return nil
        }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        // A status-3 session needs a new page-bound attestation, not another
        // playback attempt with the same cached token and stream URL.
        let now = Date()
        if let state = streamProtectionStates[videoId],
           state.sessionID == cache[videoId]?.value.sessionID {
            // A pending attestation that never resolves must not keep an old
            // page-bound session reusable forever. Status 3 always requires
            // a newly attested page.
            if state.status == 3 { return nil }
            if state.status == 2,
               now.timeIntervalSince(state.updatedAt) >= Self.attestationPendingTTL {
                return nil
            }
        }
        guard let entry = cache[videoId],
              now.timeIntervalSince(entry.created) < Self.sessionTTL else { return nil }
        return entry.value
    }

    func fetch(videoId: String, forceRefresh: Bool = false,
               completion: @escaping (Result<WebsiteSessionSnapshot, Error>) -> Void) {
        guard videoId.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil else {
            completion(.failure(CaptureError.invalidVideoID))
            return
        }
        guard isPoolWorker else {
            DispatchQueue.main.async {
                self.pageWorker(for: videoId).fetch(
                    videoId: videoId, forceRefresh: forceRefresh, completion: completion
                )
            }
            return
        }
        DispatchQueue.main.async {
            if forceRefresh {
                self.cacheLock.lock()
                self.cache[videoId] = nil
                self.cacheLock.unlock()
            } else {
                self.cacheLock.lock()
                let currentSessionID = self.cache[videoId]?.value.sessionID
                let pendingExpired = self.streamProtectionStates[videoId].map {
                    $0.sessionID == currentSessionID
                        && $0.status == 2
                        && Date().timeIntervalSince($0.updatedAt) >= Self.attestationPendingTTL
                } ?? false
                if pendingExpired {
                    self.cache[videoId] = nil
                    self.streamProtectionStates[videoId] = nil
                }
                self.cacheLock.unlock()
                if pendingExpired {
                    // A timed-out attestation must not be retried on the same
                    // hidden page: retire it so the next capture starts clean.
                    self.discardWebView()
                }
            }
            if !forceRefresh, let cached = self.cachedSession(for: videoId) {
                self.refreshCookieSnapshot(for: cached) { refreshed in
                    completion(.success(refreshed))
                }
                return
            }
            if self.activeVideoID == videoId {
                self.activeWaiters.append(completion)
            } else if self.queuedWaiters[videoId] != nil {
                self.queuedWaiters[videoId]?.append(completion)
            } else {
                self.queue.append(videoId)
                self.queuedWaiters[videoId] = [completion]
            }
            self.processNext()
        }
    }

    /// Advances the retained MWEB page to Morphe's next ad rule, then captures
    /// a fresh page-bound session. SABR asks for this after the previous capture
    /// has completed, so the page is normally idle rather than active.
    func fetchNextAdRule(videoId: String,
                         completion: @escaping (Result<WebsiteSessionSnapshot, Error>) -> Void) {
        guard isPoolWorker else {
            DispatchQueue.main.async {
                guard let worker = self.poolWorkers().first(where: { $0.ownsRetainedPage(videoId: videoId) }) else {
                    completion(.failure(CaptureError.noPageForAdRuleRetry))
                    return
                }
                worker.fetchNextAdRule(videoId: videoId, completion: completion)
            }
            return
        }
        DispatchQueue.main.async {
            self.cacheLock.lock()
            let hasCachedSession = self.cache[videoId] != nil
            self.cacheLock.unlock()
            guard self.activeVideoID == nil,
                  self.retainedPageVideoID == videoId,
                  hasCachedSession,
                  let view = self.webView else {
                completion(.failure(CaptureError.noPageForAdRuleRetry))
                return
            }

            // Re-acquire the retained page for this video. Keeping the request
            // active is essential: the JS bridge rejects captures that do not
            // belong to activeVideoID, and a queued request could otherwise
            // reuse this page for a different video before the retry completes.
            self.activeVideoID = videoId
            self.activeWaiters = [completion]
            self.adShownForActiveVideo = false
            self.idlePageCloseWorkItem?.cancel()
            self.activeCaptureStartedAt = Date()
            self.generation += 1
            self.playerWatchdogAttempts = 0
            self.capturedGeneration = nil
            let requestGeneration = self.generation
            self.cacheLock.lock()
            self.cache[videoId] = nil
            self.cacheLock.unlock()

            let script = """
            (function () {
              if (!window.__opalineAdvanceAdRule || !window.__opalineAdvanceAdRule()) return 'exhausted';
              window.__opalineSessionCaptured = false;
              var p = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
              if (!p || !p.loadVideoById) return 'no-player';
              p.loadVideoById('\(videoId)');
              if (p.mute) p.mute();
              if (p.playVideo) p.playVideo();
              return 'advanced';
            })();
            """
            view.evaluateJavaScript(script) { result, error in
                guard self.generation == requestGeneration,
                      self.activeVideoID == videoId else { return }
                guard error == nil, (result as? String) == "advanced" else {
                    self.finish(.failure(CaptureError.noMoreAdRules),
                                generation: requestGeneration, keepPage: true)
                    return
                }
                AppLog.player("website session: retrying retained MWEB page with next ad rule for " + videoId)
                self.scheduleTimeout(videoId: videoId, generation: requestGeneration)
                self.schedulePlayerWatchdog(videoId: videoId, generation: requestGeneration)
            }
        }
    }

    /// Records the server's attestation lifecycle for the video-bound MWEB session.
    /// 1 = attested, 2 = attestation pending, 3 = fresh attestation required.
    func noteStreamProtectionStatus(videoId: String, sessionID: UUID, status: Int) {
        guard (1...3).contains(status) else { return }
        guard isPoolWorker else {
            poolWorkers().first(where: { $0.owns(sessionID: sessionID, videoId: videoId) })?
                .noteStreamProtectionStatus(videoId: videoId, sessionID: sessionID, status: status)
            return
        }
        cacheLock.lock()
        // Ignore delayed UMP responses from an older capture of the same video.
        guard let session = cache[videoId]?.value, session.sessionID == sessionID else {
            cacheLock.unlock()
            return
        }
        streamProtectionStates[videoId] = StreamProtectionState(sessionID: sessionID, status: status, updatedAt: Date())
        // Bound the state map to recently active sessions.
        let cutoff = Date().addingTimeInterval(-Self.sessionTTL)
        streamProtectionStates = streamProtectionStates.filter { $0.value.updatedAt >= cutoff }
        cacheLock.unlock()
        // A confirmed stream makes its ad rule the first choice next time.
        // A rejected rule advances the preference just as Morphe does.
        Self.adRuleLock.lock()
        if status == 1, session.adRuleIndex < Self.mobileAdRuleCount {
            Self.preferredAdRuleIndex = session.adRuleIndex
        } else if status == 3, session.adRuleIndex == Self.preferredAdRuleIndex {
            // Once all mobile rules have failed, Morphe leaves ad rules disabled
            // until app restart. Index 4 is the explicit no-rule fallback.
            Self.preferredAdRuleIndex = min(session.adRuleIndex + 1, Self.mobileAdRuleCount)
        }
        Self.adRuleLock.unlock()
        DispatchQueue.main.async {
            if status == 1 {
                self.pageAttested = true
                self.idlePageCloseWorkItem?.cancel()
                self.idlePageCloseWorkItem = nil
            } else if status == 3 {
                self.pageAttested = false
            }
        }
        let label: String
        switch status {
        case 1: label = "attested"
        case 2: label = "pending"
        default: label = "required"
        }
        AppLog.player("website session stream protection: " + videoId + " -> " + label)
    }

    /// Retires a website session that the SABR server explicitly rejected.
    /// The next playback must mint a fresh page-bound session, not reuse this one.
    func invalidate(videoId: String, sessionID: UUID) {
        guard isPoolWorker else {
            poolWorkers().first(where: { $0.owns(sessionID: sessionID, videoId: videoId) })?
                .invalidate(videoId: videoId, sessionID: sessionID)
            return
        }
        DispatchQueue.main.async {
            self.cacheLock.lock()
            guard self.cache[videoId]?.value.sessionID == sessionID else {
                self.cacheLock.unlock()
                return
            }
            self.cache[videoId] = nil
            self.streamProtectionStates[videoId] = nil
            self.cacheLock.unlock()
            if self.activeVideoID == nil {
                self.discardWebView()
            } else {
                self.retirePageAfterActiveCapture = true
            }
            AppLog.player("website session invalidated after SABR rejection: " + videoId)
        }
    }

    /// WebKit notifies this observer whenever the website data store rotates cookies.
    /// Refresh cached snapshots without recreating the hidden page or its player.
    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        guard cookieStore === observedCookieStore else { return }
        cacheLock.lock()
        cookieSnapshotGeneration += 1
        let refreshGeneration = cookieSnapshotGeneration
        cacheLock.unlock()
        cookieStore.getAllCookies { [weak self, weak cookieStore] cookies in
            DispatchQueue.main.async {
                guard let self, let cookieStore,
                      cookieStore === self.observedCookieStore else { return }
                let header = Self.cookieHeader(from: cookies)
                self.cacheLock.lock()
                // A later WebKit notification may already have read a newer
                // cookie set. Never let this delayed callback roll it back.
                guard self.cookieSnapshotGeneration == refreshGeneration else {
                    self.cacheLock.unlock()
                    return
                }
                let entries = Array(self.cache)
                for (videoId, entry) in entries {
                    let old = entry.value
                    let refreshed = WebsiteSessionSnapshot(
                        sessionID: old.sessionID,
                        videoId: old.videoId,
                        adRuleIndex: old.adRuleIndex,
                        streamURL: old.streamURL,
                        ustreamerConfig: old.ustreamerConfig,
                        clientInfo: old.clientInfo,
                        poToken: old.poToken,
                        visitorData: old.visitorData,
                        userAgent: old.userAgent,
                        clientVersion: old.clientVersion,
                        cookieHeader: header,
                        origin: old.origin,
                        referer: old.referer
                    )
                    self.cache[videoId] = CachedSession(value: refreshed, created: entry.created)
                }
                self.cacheLock.unlock()
                AppLog.player("website session cookie snapshot rotated")
            }
        }
    }

    private static func cookieHeader(from cookies: [HTTPCookie]) -> String? {
        let now = Date()
        let values = cookies.filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let allowedDomain = domain == "youtube.com" || domain.hasSuffix(".youtube.com")
                || domain == "googlevideo.com" || domain.hasSuffix(".googlevideo.com")
            return allowedDomain && (cookie.expiresDate == nil || cookie.expiresDate! > now)
        }.map { $0.name + "=" + $0.value }
        let header = values.joined(separator: "; ")
        return header.isEmpty ? nil : header
    }

    /// Refreshes the cookie snapshot from WebKit before reusing a cached
    /// page-bound session. Morphe keeps website cookies current as the page
    /// rotates consent and visitor state; a frozen Cookie header can become
    /// stale while the SABR session itself is still valid.
    private func refreshCookieSnapshot(
        for session: WebsiteSessionSnapshot,
        completion: @escaping (WebsiteSessionSnapshot) -> Void
    ) {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else {
            completion(session)
            return
        }
        store.getAllCookies { [weak self] cookies in
            DispatchQueue.main.async {
                guard let self else { completion(session); return }
                let header = Self.cookieHeader(from: cookies) ?? ""
                let refreshed = WebsiteSessionSnapshot(
                    sessionID: session.sessionID,
                    videoId: session.videoId,
                    adRuleIndex: session.adRuleIndex,
                    streamURL: session.streamURL,
                    ustreamerConfig: session.ustreamerConfig,
                    clientInfo: session.clientInfo,
                    poToken: session.poToken,
                    visitorData: session.visitorData,
                    userAgent: session.userAgent,
                    clientVersion: session.clientVersion,
                    cookieHeader: header.isEmpty ? nil : header,
                    origin: session.origin,
                    referer: session.referer
                )
                var resultSnapshot = refreshed
                self.cacheLock.lock()
                if let entry = self.cache[session.videoId] {
                    if entry.value.sessionID == session.sessionID {
                        // Only refresh the exact page-bound session we read.
                        // A newer capture may have replaced it while WebKit was
                        // asynchronously enumerating cookies.
                        self.cache[session.videoId] = CachedSession(value: refreshed, created: entry.created)
                    } else {
                        // Do not hand an obsolete snapshot back to playback or
                        // overwrite the newer session's cookies and identity.
                        resultSnapshot = entry.value
                    }
                }
                self.cacheLock.unlock()
                completion(resultSnapshot)
            }
        }
    }

    func reset() {
        guard isPoolWorker else {
            DispatchQueue.main.async {
                Self.adRuleLock.lock()
                Self.preferredAdRuleIndex = 0
                Self.adRuleLock.unlock()
                self.poolWorkers().forEach { $0.reset() }
            }
            return
        }
        DispatchQueue.main.async {
            self.cacheLock.lock()
            self.cache.removeAll()
            self.streamProtectionStates.removeAll()
            // Invalidate cookie reads already in flight before clearing the page.
            self.cookieSnapshotGeneration += 1
            self.cacheLock.unlock()
            self.discardWebView()
            let error = CaptureError.reset
            self.activeWaiters.forEach { $0(.failure(error)) }
            self.queuedWaiters.values.flatMap { $0 }.forEach { $0(.failure(error)) }
            self.activeWaiters.removeAll()
            self.queuedWaiters.removeAll()
            self.queue.removeAll()
            self.activeVideoID = nil
            self.activePageAttempt = 0
            self.activeCaptureStartedAt = nil
            self.retirePageAfterActiveCapture = false
            self.generation += 1
        }
    }

    private func processNext() {
        guard activeVideoID == nil, !queue.isEmpty else { return }
        let videoId = queue.removeFirst()
        activeVideoID = videoId
        activeWaiters = queuedWaiters.removeValue(forKey: videoId) ?? []
        adShownForActiveVideo = false
        idlePageCloseWorkItem?.cancel()
        activeCaptureStartedAt = Date()
        activePageAttempt = 1
        generation += 1
        playerWatchdogAttempts = 0
        capturedGeneration = nil
        startActiveCapture(videoId: videoId, generation: generation)
    }

    /// Morphe allows up to three page attempts when a website session cannot
    /// be minted. Each retry gets a fresh WKWebView identity, while the shared
    /// website data store preserves cookies and visitor state.
    private func startActiveCapture(videoId: String, generation requestGeneration: Int) {
        guard activeVideoID == videoId, generation == requestGeneration else { return }
        if let view = webView {
            loadVideoInExistingPage(videoId, webView: view, generation: requestGeneration)
            scheduleTimeout(videoId: videoId, generation: requestGeneration)
            schedulePlayerWatchdog(videoId: videoId, generation: requestGeneration)
            return
        }

        let controller = WKUserContentController()
        controller.add(self, name: Self.handlerName)
        let initialAdRuleScript = "window.__opalineAdRuleIndex = \(self.currentAdRuleIndex());"
        controller.addUserScript(WKUserScript(source: initialAdRuleScript,
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: Self.captureScript,
            injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .default()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        view.customUserAgent = UserAgent.mobileSafari
        view.navigationDelegate = self
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        let hostWindow = (UIApplication.shared.delegate as? AppDelegate)?.window
            ?? UIApplication.shared.keyWindow
        if let hostWindow {
            hostWindow.addSubview(view)
        } else {
            AppLog.player("website session: no key window available to attach MWEB page")
        }
        webView = view

        guard let url = watchURL(videoId) else {
            finish(.failure(CaptureError.invalidWatchURL), generation: requestGeneration, keepPage: false)
            return
        }
        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        let cookieStore = configuration.websiteDataStore.httpCookieStore
        observedCookieStore = cookieStore
        cookieStore.add(self)
        // Install a WebKit-native resource filter before the first navigation.
        // Only decorative image/font requests are blocked; scripts, stylesheets,
        // XHR/fetch, BotGuard, player APIs and googlevideo media remain untouched.
        let loadGroup = DispatchGroup()
        loadGroup.enter()
        if let consent = HTTPCookie(properties: [
            .domain: ".youtube.com", .path: "/", .name: "SOCS", .value: "CAE",
            .secure: "TRUE", .expires: Date(timeIntervalSinceNow: 60 * 60 * 24 * 365)
        ]) {
            cookieStore.setCookie(consent) { loadGroup.leave() }
        } else {
            loadGroup.leave()
        }
        loadGroup.enter()
        let ruleJSON = Self.mwebResourceRules
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "opaline-mweb-resource-filter-v1",
            encodedContentRuleList: ruleJSON
        ) { ruleList, error in
            DispatchQueue.main.async {
                if let ruleList {
                    controller.add(ruleList)
                    AppLog.player("website session: installed native MWEB resource filter")
                } else {
                    // Filtering is an optimization, never a prerequisite for playback.
                    AppLog.player("website session: native resource filter unavailable; continuing unfiltered"
                        + (error.map { " (" + $0.localizedDescription + ")" } ?? ""))
                }
                loadGroup.leave()
            }
        }
        loadGroup.notify(queue: .main) { [weak self, weak view] in
            guard let self, let view,
                  self.webView === view,
                  self.generation == requestGeneration,
                  self.activeVideoID == videoId else { return }
            view.load(request)
        }
        scheduleTimeout(videoId: videoId, generation: requestGeneration)
        schedulePlayerWatchdog(videoId: videoId, generation: requestGeneration)
        AppLog.player("website session: opening isolated MWEB page for " + videoId
            + " (page attempt " + String(activePageAttempt) + "/3)")
    }

    private func retryActiveCapture(
        videoId: String, generation requestGeneration: Int, reason: String
    ) {
        guard activeVideoID == videoId, generation == requestGeneration else { return }
        let elapsed = Date().timeIntervalSince(activeCaptureStartedAt ?? Date())
        guard activePageAttempt < Self.maximumPageAttempts, elapsed < Self.captureTimeout else {
            AppLog.player("website session: page attempts exhausted for " + videoId + " (" + reason + ")")
            finish(.failure(CaptureError.timedOut), generation: requestGeneration, keepPage: false)
            return
        }
        activePageAttempt += 1
        generation += 1
        playerWatchdogAttempts = 0
        capturedGeneration = nil
        discardWebView()
        AppLog.player("website session: retrying with a fresh page for " + videoId
            + " (page attempt " + String(activePageAttempt) + "/3, " + reason + ")")
        startActiveCapture(videoId: videoId, generation: generation)
    }

    private func watchURL(_ videoId: String) -> URL? {
        guard var parts = URLComponents(string: Self.origin + "/watch") else { return nil }
        parts.queryItems = [
            URLQueryItem(name: "v", value: videoId),
            URLQueryItem(name: "bpctr", value: "9999999999"),
            URLQueryItem(name: "has_verified", value: "1")
        ]
        return parts.url
    }

    private func scheduleTimeout(videoId: String, generation requestGeneration: Int) {
        let elapsed = Date().timeIntervalSince(activeCaptureStartedAt ?? Date())
        let remaining = max(0, Self.captureTimeout - elapsed)
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self, self.generation == requestGeneration,
                  self.activeVideoID == videoId else { return }
            // A single deadline covers every page attempt. A timeout is terminal;
            // only an early navigation/renderer failure earns another attempt.
            AppLog.player("website session: total 12-second capture deadline reached for " + videoId)
            self.finish(.failure(CaptureError.timedOut), generation: requestGeneration, keepPage: false)
        }
    }

    /// Recovers a page whose player did not emit a SABR request, without rebuilding WKWebView.
    private func schedulePlayerWatchdog(
        videoId: String, generation requestGeneration: Int, delay: TimeInterval = 3
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == requestGeneration,
                  self.activeVideoID == videoId,
                  self.capturedGeneration != requestGeneration,
                  let view = self.webView else { return }
            guard self.playerWatchdogAttempts < 5 else { return }
            let script = """
            (function () {
              var id = '\(videoId)';
              var p = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
              if (!p || !p.loadVideoById) return 'no-player';
              try {
                var d = p.getVideoData && p.getVideoData();
                var matches = !!(d && d.video_id === id);
                // Check only a response belonging to this video, not a stale player response.
                var response = p.getPlayerResponse && p.getPlayerResponse();
                var responseId = response && response.videoDetails && response.videoDetails.videoId;
                var playability = response && response.playabilityStatus && response.playabilityStatus.status;
                if (responseId === id && playability && playability !== 'OK') return 'unplayable:' + playability;
                var state = p.getPlayerState ? p.getPlayerState() : -1;
                if (matches && (state === 1 || state === 3)) return 'active';
                if (!matches || state === -1 || state === 0) p.loadVideoById(id);
                if (p.mute) p.mute();
                if (p.playVideo) p.playVideo();
                return 'recovered:' + state;
              } catch (_) { return 'error'; }
            })();
            """
            view.evaluateJavaScript(script) { [weak self] result, error in
                guard let self, self.generation == requestGeneration,
                      self.activeVideoID == videoId,
                      self.capturedGeneration != requestGeneration else { return }
                if error == nil, let result = result as? String,
                   result.hasPrefix("unplayable:") {
                    let status = String(result.dropFirst("unplayable:".count))
                    AppLog.player("website session: YouTube reports unplayable video " + videoId + " (" + status + "); trying next MWEB ad rule")
                    let advanceScript = """
                    (function () {
                      if (!window.__opalineAdvanceAdRule || !window.__opalineAdvanceAdRule()) return 'exhausted';
                      var p = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
                      if (!p || !p.loadVideoById) return 'no-player';
                      p.loadVideoById('\(videoId)');
                      if (p.mute) p.mute();
                      if (p.playVideo) p.playVideo();
                      return 'advanced';
                    })();
                    """
                    view.evaluateJavaScript(advanceScript) { [weak self] nextResult, nextError in
                        guard let self, self.generation == requestGeneration,
                              self.activeVideoID == videoId,
                              self.capturedGeneration != requestGeneration else { return }
                        if nextError == nil, (nextResult as? String) == "advanced" {
                            self.playerWatchdogAttempts = 0
                            AppLog.player("website session: advanced MWEB ad rule for " + videoId)
                            self.schedulePlayerWatchdog(videoId: videoId, generation: requestGeneration, delay: 1)
                        } else {
                            AppLog.player("website session: MWEB ad rules exhausted for " + videoId)
                            self.finish(
                                .failure(CaptureError.unplayable(status)),
                                generation: requestGeneration,
                                keepPage: false
                            )
                        }
                    }
                    return
                }
                if error == nil, (result as? String) == "active" {
                    // The page is already playing/buffering; do not interrupt it
                    // or spend a recovery attempt just because capture is late.
                    self.schedulePlayerWatchdog(videoId: videoId, generation: requestGeneration, delay: 1)
                    return
                }
                self.playerWatchdogAttempts += 1
                let attempt = self.playerWatchdogAttempts
                AppLog.player("website session: player watchdog attempt "
                    + String(attempt) + " for " + videoId
                    + (error == nil ? " -> " + String(describing: result ?? "nil") : " failed"))
                self.schedulePlayerWatchdog(videoId: videoId, generation: requestGeneration, delay: 1)
            }
        }
    }

    private func loadVideoInExistingPage(
        _ videoId: String, webView: WKWebView, generation requestGeneration: Int
    ) {
        let script = """
        (function () {
          var id = '\(videoId)';
          // Ad-rule and BotGuard retry state belong to one video, not to the page lifetime.
          window.__opalineAdRuleIndex = \(self.currentAdRuleIndex());
          window.__opalineBotGuardRestarted = false;
          window.__opalineSessionCaptured = false;
          var p = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
          if (!p || !p.loadVideoById) return 'no player';
          try { history.replaceState(history.state, '', '/watch?v=' + id + '&has_verified=1&bpctr=9999999999'); } catch (_) {}
          if (p.mute) p.mute();
          p.loadVideoById(id);
          if (p.playVideo) p.playVideo();
          return 'ok';
        })();
        """
        webView.evaluateJavaScript(script) { [weak self, weak webView] result, error in
            guard let self, let webView,
                  self.generation == requestGeneration,
                  self.activeVideoID == videoId else { return }
            if error != nil || (result as? String) != "ok" {
                guard let url = self.watchURL(videoId) else {
                    self.finish(.failure(CaptureError.invalidWatchURL), generation: requestGeneration, keepPage: false)
                    return
                }
                webView.load(URLRequest(url: url))
            }
        }
    }

    /// Morphe keeps an attested page for reuse, but retires an unattested page once idle.
    private func scheduleIdlePageCloseIfNeeded() {
        idlePageCloseWorkItem?.cancel()
        guard !pageAttested, retainedPageVideoID != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.activeVideoID == nil,
                  !self.pageAttested, self.retainedPageVideoID != nil else { return }
            AppLog.player("website session: closing unattested MWEB page after five idle minutes")
            self.discardWebView()
        }
        idlePageCloseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleUnattestedPageTTL, execute: work)
    }

    private func discardWebView() {
        idlePageCloseWorkItem?.cancel()
        idlePageCloseWorkItem = nil
        pageAttested = false
        retainedPageVideoID = nil
        if let store = observedCookieStore {
            store.remove(self)
            observedCookieStore = nil
        }
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let frameHost = message.frameInfo.securityOrigin.host.lowercased()
        guard message.name == Self.handlerName,
              message.frameInfo.securityOrigin.protocol == "https",
              frameHost == "youtube.com" || frameHost.hasSuffix(".youtube.com"),
              let payload = message.body as? [String: Any],
              let videoId = activeVideoID else { return }

        // Morphe checks for an ad before validating request identity: it must
        // reload the target video rather than capture the ad's stream.
        if payload["adShowing"] as? Bool == true {
            guard !adShownForActiveVideo, let view = webView else { return }
            adShownForActiveVideo = true
            AppLog.player("website session: detected in-player ad; reloading requested video " + videoId)
            let script = """
            (function () {
              var id = '\(videoId)';
              var p = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
              if (!p || !p.loadVideoById) return 'no-player';
              p.loadVideoById(id);
              if (p.mute) p.mute();
              if (p.playVideo) p.playVideo();
              return 'reloaded';
            })();
            """
            view.evaluateJavaScript(script) { [weak self] result, error in
                guard let self, self.activeVideoID == videoId else { return }
                if error != nil || (result as? String) != "reloaded" {
                    AppLog.player("website session: could not reload after ad detection for " + videoId)
                }
            }
            return
        }

        let pageVideoId = payload["pageVideoId"] as? String ?? ""
        let playerVideoId = payload["playerVideoId"] as? String ?? ""
        let responseVideoId = payload["responseVideoId"] as? String ?? ""
        // YouTube may restore an old watch URL after loadVideoById even while
        // the actual player and its response already belong to the target.
        let addressChanged = !pageVideoId.isEmpty && pageVideoId != videoId
            && playerVideoId == videoId && responseVideoId == videoId
        if addressChanged {
            let script = "try { history.replaceState(history.state, '', '/watch?v=\(videoId)&has_verified=1&bpctr=9999999999'); } catch (_) {}"
            webView?.evaluateJavaScript(script)
        }

        guard (pageVideoId.isEmpty || pageVideoId == videoId || addressChanged),
              (playerVideoId.isEmpty || playerVideoId == videoId),
              (responseVideoId.isEmpty || responseVideoId == videoId),
              let rawURL = payload["url"] as? String,
              let encodedBody = payload["body"] as? String,
              let body = Data(base64Encoded: encodedBody),
              let userAgent = payload["userAgent"] as? String,
              let visitor = payload["visitorData"] as? String,
              let url = URL(string: rawURL),
              url.scheme?.lowercased() == "https",
              let streamHost = url.host?.lowercased(),
              streamHost == "googlevideo.com" || streamHost.hasSuffix(".googlevideo.com"),
              url.user == nil, url.password == nil,
              url.path.contains("/videoplayback") else { return }

        let fields = Protobuf.parse(body)
        let adRuleIndex = payload["adRuleIndex"] as? Int ?? 0
        let responseStreamId = payload["responseStreamId"] as? String ?? ""
        let requestStreamId = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "id" })?.value ?? ""
        guard (responseStreamId.isEmpty || requestStreamId.isEmpty || responseStreamId == requestStreamId),
              let config = fields.data(5), let streamerContext = fields.data(19) else { return }
        let context = Protobuf.parse(streamerContext)
        guard let clientInfo = context.data(1), let poToken = context.data(2),
              poToken.count >= Self.minimumPoTokenBytes else { return }

        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = (components?.queryItems ?? []).filter { $0.name != "rn" }
        components?.queryItems = queryItems
        guard let streamURL = components?.url,
              let clientVersion = payload["clientVersion"] as? String,
              !clientVersion.isEmpty else { return }

        let captureGeneration = generation
        capturedGeneration = captureGeneration
        webView?.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            DispatchQueue.main.async {
            guard let self, self.generation == captureGeneration,
                  self.activeVideoID == videoId else { return }
            let cookieHeader = Self.cookieHeader(from: cookies)
            let session = WebsiteSessionSnapshot(sessionID: UUID(), videoId: videoId,
                adRuleIndex: min(max(adRuleIndex, 0), Self.mobileAdRuleCount), streamURL: streamURL,
                ustreamerConfig: config, clientInfo: clientInfo, poToken: poToken,
                visitorData: visitor.isEmpty ? nil : visitor, userAgent: userAgent,
                clientVersion: clientVersion, cookieHeader: cookieHeader?.isEmpty == false ? cookieHeader : nil,
                origin: Self.origin, referer: Self.origin + "/")
            self.cacheLock.lock()
            self.cache[videoId] = CachedSession(value: session, created: Date())
            self.cacheLock.unlock()
            AppLog.player("website session captured: " + videoId + ", token " + String(poToken.count) + "B, clientInfo " + String(clientInfo.count) + "B")
            self.webView?.evaluateJavaScript("window.__opalineSessionCaptured = true;")
            self.finish(.success(session), generation: captureGeneration)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        // Start muted playback so MWEB emits its SABR request and runs BotGuard.
        webView.evaluateJavaScript("""
            (function () {
              var p = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
              if (p && p.mute) p.mute();
              if (p && p.playVideo) p.playVideo();
            })();
            """)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        if let videoId = activeVideoID {
            retryActiveCapture(
                videoId: videoId,
                generation: generation,
                reason: "WebKit content process terminated"
            )
        } else {
            AppLog.player("website session: closing idle page after WebKit content process termination")
            discardWebView()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failNavigation(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failNavigation(error)
    }

    private func failNavigation(_ error: Error) {
        guard activeVideoID != nil else { return }
        retryActiveCapture(videoId: activeVideoID ?? "", generation: generation, reason: "navigation failed: " + error.localizedDescription)
    }

    private func finish(
        _ result: Result<WebsiteSessionSnapshot, Error>,
        generation expected: Int,
        keepPage: Bool = true
    ) {
        guard expected == generation, activeVideoID != nil else { return }
        let completedVideoID = activeVideoID
        let waiters = activeWaiters
        activeWaiters.removeAll()
        activeVideoID = nil
        activePageAttempt = 0
        activeCaptureStartedAt = nil
        let pageMustBeRetired = retirePageAfterActiveCapture
        retirePageAfterActiveCapture = false
        if keepPage && !pageMustBeRetired {
            retainedPageVideoID = completedVideoID
            scheduleIdlePageCloseIfNeeded()
        } else {
            discardWebView()
        }
        waiters.forEach { $0(result) }
        processNext()
    }

    private enum CaptureError: LocalizedError {
        case invalidVideoID, invalidWatchURL, timedOut, reset, noPageForAdRuleRetry, noMoreAdRules
        case unplayable(String)
        var errorDescription: String? {
            switch self {
            case .invalidVideoID: "Invalid YouTube video id"
            case .invalidWatchURL: "Could not build the YouTube watch URL"
            case .timedOut: "YouTube website did not provide a usable SABR session in time"
            case .reset: "Website session capture was reset"
            case .noPageForAdRuleRetry: "Website session page is unavailable for ad-rule retry"
            case .noMoreAdRules: "No more MWEB ad rules remain to try"
            case .unplayable(let status): "YouTube player reports unplayable video: " + status
            }
        }
    }

    private static let captureScript = #"""
    (function () {
      if (window.__opalineWebsiteSessionHook) return;
      window.__opalineWebsiteSessionHook = true;
      var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.opalineWebsiteSession;
      if (!bridge) return;
      function isMedia(url) { return typeof url === 'string' && url.indexOf('googlevideo.com/videoplayback') >= 0; }
      function isBlocked(url) {
        if (typeof url !== 'string') return false;
        return ['/api/stats/', '/ptracking', '/youtubei/v1/log_event',
          '/youtubei/v1/feedback', '/youtubei/v1/player/ad_break', '/generate_204',
          '/csi_204', '/pagead/', '/get_midroll_', 'doubleclick.net',
          'googlesyndication.com', 'googleadservices.com', 'play.google.com/log',
          'i.ytimg.com', 'yt3.ggpht.com', 'yt3.googleusercontent.com',
          'fonts.gstatic.com', 'fonts.googleapis.com'].some(function (part) { return url.indexOf(part) >= 0; });
      }
      function asBytes(body) {
        return Promise.resolve(body).then(function (v) {
          if (v instanceof ArrayBuffer) return new Uint8Array(v);
          if (ArrayBuffer.isView(v)) return new Uint8Array(v.buffer, v.byteOffset, v.byteLength);
          if (typeof Blob !== 'undefined' && v instanceof Blob) return v.arrayBuffer().then(function (b) { return new Uint8Array(b); });
          if (typeof v === 'string') return new TextEncoder().encode(v);
          return null;
        });
      }
      function b64(data) {
        var text = '';
        for (var i = 0; i < data.length; i += 32768) text += String.fromCharCode.apply(null, data.subarray(i, i + 32768));
        return btoa(text);
      }
      function player() {
        return document.getElementById('movie_player') || document.querySelector('.html5-video-player');
      }
      function currentVideo() {
        try {
          var id = new URL(location.href).searchParams.get('v');
          if (id) return id;
          var p = player();
          var d = p && p.getVideoData && p.getVideoData();
          return d && d.video_id || '';
        } catch (_) { return ''; }
      }
      function playerVideoId() {
        try { var p = player(), d = p && p.getVideoData && p.getVideoData(); return d && d.video_id || ''; }
        catch (_) { return ''; }
      }
      function responseInfo() {
        try {
          var p = player(), r = p && p.getPlayerResponse && p.getPlayerResponse();
          var video = r && r.videoDetails && r.videoDetails.videoId || '';
          var stream = r && r.streamingData && r.streamingData.serverAbrStreamingUrl || '';
          return { videoId: video, streamId: stream ? (new URL(stream)).searchParams.get('id') || '' : '' };
        } catch (_) { return { videoId: '', streamId: '' }; }
      }
      function visitor() {
        try { return ytcfg.get('INNERTUBE_CONTEXT').client.visitorData || ''; }
        catch (_) { return ''; }
      }
      // Match Morphe's MWEB ad-rule order: pyv, two no-ad params, lact, then none.
      var opalineAdRules = ['pyv', 'params:eAFgAQ', 'params:YAF4AaIGAS4', 'lact', ''];
      if (typeof window.__opalineAdRuleIndex !== 'number') window.__opalineAdRuleIndex = 0;
      window.__opalineAdvanceAdRule = function () {
        if (window.__opalineAdRuleIndex >= opalineAdRules.length - 1) return false;
        window.__opalineAdRuleIndex++;
        return true;
      };
      // Match Morphe: Premium web memberships already have no ads and
      // must keep their Premium stream formats. Do not rewrite their player requests.
      function premiumMembership() {
        try {
          var sources = [window.ytInitialPlayerResponse, window.ytInitialData];
          for (var i = 0; i < sources.length; i++) {
            var tracking = sources[i] && sources[i].responseContext &&
              sources[i].responseContext.serviceTrackingParams;
            if (!tracking) continue;
            for (var j = 0; j < tracking.length; j++) {
              var params = tracking[j].params || [];
              for (var k = 0; k < params.length; k++) {
                if (params[k].key === 'premium_membership') return String(params[k].value);
              }
            }
          }
        } catch (_) {}
        return '';
      }
      function isPremium() {
        var membership = premiumMembership();
        return membership !== '' && !/^non/i.test(membership);
      }
      var stringifyOriginal = JSON.stringify;
      JSON.stringify = function (value) {
        try {
          var pc = value && value.context && value.videoId && value.playbackContext;
          if (pc && pc.contentPlaybackContext && !isPremium()) {
            var rule = opalineAdRules[window.__opalineAdRuleIndex] || '';
            var copy = Object.assign({}, value);
            if (rule === 'pyv' && !pc.adPlaybackContext) {
              copy.playbackContext = Object.assign({}, pc, { adPlaybackContext: { pyv: true } });
            } else if (rule.indexOf('params:') === 0 && !value.params) {
              copy.params = rule.substring(7);
            } else if (rule === 'lact') {
              copy.playbackContext = Object.assign({}, pc, {
                contentPlaybackContext: Object.assign({}, pc.contentPlaybackContext, {
                  lactMilliseconds: String(Date.now())
                })
              });
            }
            var args = Array.prototype.slice.call(arguments);
            args[0] = copy;
            return stringifyOriginal.apply(this, args);
          }
        } catch (_) {}
        return stringifyOriginal.apply(this, arguments);
      };
      function isBotGuardDone(url) {
        return typeof url === 'string' &&
          (url.indexOf('/api/jnn/v1/GenerateIT') >= 0 || url.indexOf('/youtubei/v1/att/log') >= 0);
      }
      function restartAfterBotGuard() {
        if (window.__opalineBotGuardRestarted) return;
        window.__opalineBotGuardRestarted = true;
        function reloadForPoToken() {
          if (window.__opalineSessionCaptured) return;
          var id = currentVideo();
          var p = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
          if (id && p && p.loadVideoById) {
            if (p.mute) p.mute();
            p.loadVideoById(id);
            if (p.playVideo) p.playVideo();
          }
        }
        // Morphe retries after BotGuard twice: once after 300 ms and once
        // 1.5 s later if the player still has not emitted a usable session.
        setTimeout(reloadForPoToken, 300);
        setTimeout(reloadForPoToken, 1800);
      }
      function capture(url, body) {
        if (window.__opalineSessionCaptured) return;
        asBytes(body).then(function (data) {
          if (window.__opalineSessionCaptured || !data || !data.length) return;
          if (data && data.length) {
            var response = responseInfo();
            var p = player();
            var adShowing = !!(p && p.classList &&
              (p.classList.contains('ad-showing') || p.classList.contains('ad-interrupting')));
            bridge.postMessage({
            videoId: currentVideo(), pageVideoId: currentVideo(), playerVideoId: playerVideoId(),
            responseVideoId: response.videoId, responseStreamId: response.streamId,
            adShowing: adShowing,
            url: String(url), body: b64(data),
            visitorData: visitor(), userAgent: navigator.userAgent,
            clientVersion: (function () {
              try { return ytcfg.get('INNERTUBE_CONTEXT').client.clientVersion || ''; }
              catch (_) { return ''; }
            })(),
            adRuleIndex: window.__opalineAdRuleIndex || 0
            });
          }
        }).catch(function () {});
      }
      var fetchOriginal = window.fetch;
      window.fetch = function (input, init) {
        var url = input instanceof Request ? input.url : String(input);
        if (isBlocked(url)) return Promise.resolve(new Response('', { status: 204 }));
        if (isBotGuardDone(url)) {
          return fetchOriginal.apply(this, arguments).then(function (response) {
            if (response.ok) restartAfterBotGuard();
            return response;
          });
        }
        if (isMedia(url)) {
          var body = init && init.body;
          if (body == null && input instanceof Request) {
            try { body = input.clone().arrayBuffer(); } catch (_) {}
          }
          if (body != null) capture(url, body);
          return Promise.reject(new TypeError('media held by Opaline website-session capture'));
        }
        return fetchOriginal.apply(this, arguments);
      };
      var openOriginal = XMLHttpRequest.prototype.open;
      var sendOriginal = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function (method, url) {
        this.__opalineURL = String(url);
        return openOriginal.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function (body) {
        if (isBlocked(this.__opalineURL)) { try { this.abort(); } catch (_) {} return; }
        if (isBotGuardDone(this.__opalineURL)) {
          this.addEventListener('load', function () {
            if (this.status >= 200 && this.status < 300) restartAfterBotGuard();
          });
        }
        if (isMedia(this.__opalineURL)) {
          if (body != null) capture(this.__opalineURL, body);
          try { this.abort(); } catch (_) {}
          return;
        }
        return sendOriginal.apply(this, arguments);
      };
    })();
    """#
}
