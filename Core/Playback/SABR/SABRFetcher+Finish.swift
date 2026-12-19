import Foundation

/// Carries timing and retry state while a SABR segment is being completed.
struct SABRFinishContext {
    let started: Date
    let protectionRetryCount: Int
    let redirectCount: Int
    let reloadRetryCount: Int
    let seekRetryCount: Int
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
                seekRetryCount: context.seekRetryCount,
                completion: completion
            )
            return
        }
        if let token = collector.reloadPlaybackToken {
            reloadAndRetry(
                token,
                request: collector.request,
                retryCount: context.reloadRetryCount,
                completion: completion
            )
            return
        }
        apply(collector.policy)
        applyNoDataTimeout(collector.noDataTimeoutMs)
        contextStore.apply(collector.contextParts)
        guard validate(result, collector: collector, completion: completion) else {
            return
        }
        if followSeekIfNeeded(collector, context: context, completion: completion) {
            return
        }
        if followRedirectIfNeeded(collector, context: context, completion: completion) {
            return
        }
        if let failure = collector.failure {
            completion(.failure(failure))
            return
        }
        if collector.streamProtectionStatus == 3 {
            completion(.failure(SABRError.server("stream protection requires unsupported attestation")))
            return
        }
        guard let data = collector.segment else {
            retryOrFailMissingMedia(
                collector,
                retryCount: context.protectionRetryCount,
                reloadRetryCount: context.reloadRetryCount,
                seekRetryCount: context.seekRetryCount,
                completion: completion
            )
            return
        }
        recordDeliveredRange(for: collector)
        logDelivery(data, collector: collector, started: context.started)
        completion(.success(data))
    }

    private func reloadAndRetry(
        _ token: String,
        request: SABRSegmentRequest,
        retryCount: Int,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        guard !isStopped, retryCount < 2, let reloadHandler else {
            completion(.failure(SABRError.server(
                "SABR player reload retry limit reached or unavailable"
            )))
            return
        }
        AppLog.hls("sabr: reloading player response (\(retryCount + 1)/2)")
        reloadSession(token: token) { [weak self] result in
            guard let self, !self.isStopped else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success:
                self.fetch(
                    request,
                    protectionRetryCount: 0,
                    redirectCount: 0,
                    reloadRetryCount: retryCount + 1,
                    seekRetryCount: 0,
                    completion: completion
                )
            }
        }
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

    private func followSeekIfNeeded(
        _ collector: SABRSegmentCollector,
        context: SABRFinishContext,
        completion: @escaping (Result<Data, Error>) -> Void
    ) -> Bool {
        guard let targetMs = collector.seekTimeMs, !collector.request.isInit else {
            return false
        }
        guard context.seekRetryCount < 2 else {
            completion(.failure(SABRError.server("SABR seek directive loop")))
            return true
        }
        let old = collector.request
        let redirected = SABRSegmentRequest(
            format: old.format,
            other: old.other,
            sequence: old.sequence,
            timeMs: targetMs,
            initRange: old.initRange
        )
        AppLog.hls("sabr seek directive: \(old.timeMs)ms -> \(targetMs)ms")
        fetch(
            redirected,
            protectionRetryCount: context.protectionRetryCount,
            redirectCount: context.redirectCount,
            reloadRetryCount: context.reloadRetryCount,
            seekRetryCount: context.seekRetryCount + 1,
            completion: completion
        )
        return true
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
            seekRetryCount: context.seekRetryCount,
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

    private func recordDeliveredRange(for collector: SABRSegmentCollector) {
        guard let range = collector.deliveredRange else {
            return
        }
        lock.lock()
        lastSegment[collector.request.format.itag] = range
        lock.unlock()
    }

    private func retryOrFailMissingMedia(
        _ collector: SABRSegmentCollector,
        retryCount: Int,
        reloadRetryCount: Int,
        seekRetryCount: Int,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        AppLog.hls("sabr \(collector.noMediaLine)")
        guard collector.streamProtectionStatus == 2,
              retryCount < collector.streamProtectionMaxRetries else {
            let detail = collector.streamProtectionStatus == 3
                ? "attestation required; refresh the playback identity"
                : "no media returned"
            completion(.failure(SABRError.server(detail)))
            return
        }
        let delayMs = max(collector.policy?.backoffMs ?? 0, 1_000)
        AppLog.hls("sabr protection pending; retrying once in \(delayMs)ms")
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + Double(delayMs) / 1_000
        ) { [weak self] in
            self?.fetch(
                collector.request,
                protectionRetryCount: retryCount + 1,
                reloadRetryCount: reloadRetryCount,
                seekRetryCount: seekRetryCount,
                completion: completion
            )
        }
    }
}
