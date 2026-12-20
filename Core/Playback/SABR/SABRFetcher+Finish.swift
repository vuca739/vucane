import Foundation

/// Carries timing and retry state while a SABR segment is being completed.
struct SABRFinishContext {
    let started: Date
    let protectionRetryCount: Int
    let redirectCount: Int
    let reloadRetryCount: Int
    let transientRetryCount: Int
    let websiteSessionID: UUID?
    let sessionGeneration: Int
}

extension SABRFetcher {
    func finish(
        _ result: Result<HTTPResponse, Error>,
        collector: SABRSegmentCollector,
        context: SABRFinishContext,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        guard isCurrentSession(context.sessionGeneration) else {
            fetch(
                collector.request,
                protectionRetryCount: 0,
                reloadRetryCount: context.reloadRetryCount,
                transientRetryCount: context.transientRetryCount,
                completion: completion
            )
            return
        }
        if let token = collector.reloadPlaybackToken {
            reloadAndRetry(
                token,
                request: collector.request,
                retryCount: context.reloadRetryCount,
                websiteSessionID: context.websiteSessionID,
                completion: completion
            )
            return
        }
        if case .success(let response) = result,
           response.status == 403, !collector.isDone {
            AppLog.hls("sabr HTTP 403; refreshing player response")
            reloadAndRetry(
                "",
                request: collector.request,
                retryCount: context.reloadRetryCount,
                websiteSessionID: context.websiteSessionID,
                completion: completion
            )
            return
        }
        if retryTransientSegmentIfNeeded(result, collector: collector, context: context, completion: completion) {
            return
        }
        guard applyResponseState(
            policy: collector.policy,
            noDataTimeoutMs: collector.noDataTimeoutMs,
            contextParts: collector.contextParts,
            sessionGeneration: context.sessionGeneration
        ) else {
            fetch(
                collector.request,
                protectionRetryCount: 0,
                reloadRetryCount: context.reloadRetryCount,
                completion: completion
            )
            return
        }
        guard validate(result, collector: collector, completion: completion) else {
            return
        }
        if let status = collector.streamProtectionStatus {
            let lifecycle = recordStreamProtectionStatus(
                status,
                sessionGeneration: context.sessionGeneration
            )
            guard lifecycle.accepted else {
                fetch(
                    collector.request,
                    protectionRetryCount: 0,
                    reloadRetryCount: context.reloadRetryCount,
                    transientRetryCount: context.transientRetryCount,
                    completion: completion
                )
                return
            }
            streamProtectionStatusHandler?(context.websiteSessionID, status)
            if lifecycle.shouldFailInitialPending {
                // Morphe's WebsiteStream rejects an initial pending status.
                // Ad backoff controls pacing only; it does not attest the session.
                AppLog.hls("sabr initial stream protection is pending; retiring website session")
                sessionFailureHandler?(context.websiteSessionID)
                completion(.failure(SABRError.server(
                    "website session attestation was pending at stream start"
                )))
                return
            }
        }
        if followRedirectIfNeeded(collector, context: context, completion: completion) {
            return
        }
        if let failure = collector.failure {
            sessionFailureHandler?(context.websiteSessionID)
            completion(.failure(failure))
            return
        }
        if collector.streamProtectionStatus == 3 {
            AppLog.hls("sabr attestation required; retiring the rejected website page before minting a fresh client-bound token")
            // Morphe's onSessionFailed permanently retires the page whose stream
            // the server refused to attest. Reusing its WebView would keep the
            // same visitor/BotGuard identity and can repeat the refusal.
            sessionFailureHandler?(context.websiteSessionID)
            reloadAndRetry(
                SABRFetcher.attestationRefreshToken,
                request: collector.request,
                retryCount: context.reloadRetryCount,
                websiteSessionID: context.websiteSessionID,
                completion: completion
            )
            return
        }
        guard let data = collector.segment else {
            retryOrFailMissingMedia(
                collector,
                retryCount: context.protectionRetryCount,
                reloadRetryCount: context.reloadRetryCount,
                websiteSessionID: context.websiteSessionID,
                completion: completion
            )
            return
        }
        if let range = collector.deliveredRange,
           !recordDeliveredRange(range, sessionGeneration: context.sessionGeneration) {
            fetch(
                collector.request,
                protectionRetryCount: 0,
                reloadRetryCount: context.reloadRetryCount,
                completion: completion
            )
            return
        }
        guard isCurrentSession(context.sessionGeneration) else {
            fetch(
                collector.request,
                protectionRetryCount: 0,
                reloadRetryCount: context.reloadRetryCount,
                completion: completion
            )
            return
        }
        logDelivery(data, collector: collector, started: context.started)
        completion(.success(data))
    }

    private func reloadAndRetry(
        _ token: String,
        request: SABRSegmentRequest,
        retryCount: Int,
        websiteSessionID: UUID?,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        guard !isStopped, retryCount < 4, let reloadHandler else {
            if token == SABRFetcher.adRuleRetryToken {
                // The MWEB page has exhausted its ad-rule variants (or is
                // unavailable). Retire its cached session so the next playback
                // starts from a clean website page instead of looping on it.
                sessionFailureHandler?(websiteSessionID)
            }
            completion(.failure(SABRError.server(
                "SABR playback-session retry limit reached or unavailable"
            )))
            return
        }
        AppLog.hls("sabr: refreshing player response (\(retryCount + 1)/4)")
        reloadSession(token: token) { [weak self] result in
            guard let self else {
                completion(.failure(SABRError.stalled))
                return
            }
            guard !self.isStopped else {
                completion(.failure(SABRError.stalled))
                return
            }
            switch result {
            case .failure(let error):
                if token == SABRFetcher.adRuleRetryToken {
                    // No more usable MWEB ad rules: discard the rejected page
                    // and its cached session before another playback attempt.
                    self.sessionFailureHandler?(websiteSessionID)
                }
                completion(.failure(error))
            case .success:
                self.fetch(
                    request,
                    protectionRetryCount: 0,
                    redirectCount: 0,
                    reloadRetryCount: retryCount + 1,
                    completion: completion
                )
            }
        }
    }

    /// Retry only transient transport/server failures. Segment POSTs are idempotent
    /// for a fixed playback position; keep retries bounded to avoid retry storms.
    private func retryTransientSegmentIfNeeded(
        _ result: Result<HTTPResponse, Error>,
        collector: SABRSegmentCollector,
        context: SABRFinishContext,
        completion: @escaping (Result<Data, Error>) -> Void
    ) -> Bool {
        guard !collector.isDone, context.transientRetryCount < 2 else {
            return false
        }
        let retryable: Bool
        switch result {
        case .failure:
            retryable = true
        case .success(let response):
            retryable = [408, 425, 429, 500, 502, 503, 504].contains(response.status)
        }
        guard retryable else { return false }
        let delay = 0.5 * pow(2.0, Double(context.transientRetryCount))
        AppLog.hls(
            "sabr transient segment failure; retry \(context.transientRetryCount + 1)/2 in \(Int(delay * 1_000))ms"
        )
        fetchAfter(
            collector.request,
            delay: delay,
            protectionRetryCount: context.protectionRetryCount,
            reloadRetryCount: context.reloadRetryCount,
            transientRetryCount: context.transientRetryCount + 1,
            completion: completion
        )
        return true
    }

    private func validate(
        _ result: Result<HTTPResponse, Error>,
        collector: SABRSegmentCollector,
        completion: @escaping (Result<Data, Error>) -> Void
    ) -> Bool {
        switch result {
        case .failure(let error) where !collector.isDone:
            completion(.failure(error))
            return false
        case .success(let response) where response.status != 200 && !collector.isDone:
            completion(.failure(refusal(response, label: collector.label)))
            return false
        default:
            return true
        }
    }

    private func followRedirectIfNeeded(
        _ collector: SABRSegmentCollector,
        context: SABRFinishContext,
        completion: @escaping (Result<Data, Error>) -> Void
    ) -> Bool {
        guard let redirect = collector.redirectURL else {
            return false
        }
        guard context.redirectCount < 5 else {
            completion(.failure(SABRError.server("too many SABR redirects")))
            return true
        }
        lock.lock()
        redirectedURL = redirect
        // A redirect changes the media endpoint, not the playback session.
        lock.unlock()
        AppLog.hls("sabr redirect: following googlevideo endpoint")
        fetch(
            collector.request,
            protectionRetryCount: context.protectionRetryCount,
            redirectCount: context.redirectCount + 1,
            reloadRetryCount: context.reloadRetryCount,
            transientRetryCount: context.transientRetryCount,
            completion: completion
        )
        return true
    }

    private func logDelivery(_ data: Data, collector: SABRSegmentCollector, started: Date) {
        let elapsed = Int(Date().timeIntervalSince(started) * 1_000)
        AppLog.hls(
            "sabr \(collector.label) -> \(data.count)B of \(collector.received)B in \(elapsed)ms"
        )
    }

    private func adsSessionRetryIsNeeded(_ collector: SABRSegmentCollector) -> Bool {
        collector.streamProtectionStatus == nil && (collector.policy?.backoffMs ?? 0) > 0
    }

    private func retryOrFailMissingMedia(
        _ collector: SABRSegmentCollector,
        retryCount: Int,
        reloadRetryCount: Int,
        websiteSessionID: UUID?,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        AppLog.hls("sabr \(collector.noMediaLine)")
        // A positive pre-status backoff means the server is still processing
        // the website session (for example, waiting for session ads). Keep the
        // same page-bound session and let fetch() honor backoffUntil before
        // asking for this segment again. Do not consume another ad rule here.
        if adsSessionRetryIsNeeded(collector), retryCount < 3 {
            AppLog.hls("sabr website session has a pre-status backoff; retrying same segment after server backoff")
            fetch(
                collector.request,
                protectionRetryCount: retryCount + 1,
                reloadRetryCount: reloadRetryCount,
                completion: completion
            )
            return
        }
        guard collector.streamProtectionStatus == 2 else {
            // A response without media and without an attestation-pending status
            // is not a reusable website session. Retire it before the next play.
            sessionFailureHandler?(websiteSessionID)
            completion(.failure(SABRError.server("no media returned")))
            return
        }
        if retryCount < collector.streamProtectionMaxRetries {
            let delayMs = max(collector.policy?.backoffMs ?? 0, 1_000)
            AppLog.hls(
                "sabr attestation pending; retry \(retryCount + 1)/\(collector.streamProtectionMaxRetries) in \(delayMs)ms"
            )
            fetchAfter(
                collector.request,
                delay: Double(delayMs) / 1_000,
                protectionRetryCount: retryCount + 1,
                reloadRetryCount: reloadRetryCount,
                completion: completion
            )
            return
        }
        AppLog.hls("sabr attestation stayed pending; requesting a fresh token")
        reloadAndRetry(
            SABRFetcher.adRuleRetryToken,
            request: collector.request,
            retryCount: reloadRetryCount,
            websiteSessionID: websiteSessionID,
            completion: completion
        )
    }
}
