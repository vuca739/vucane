import Foundation
import QuartzCore

// MARK: - Streaming the bytes

extension InnertubeVideoSource {
    /// Lets go of the active delivery — for SABR that takes down its session
    /// and loopback server, which otherwise live as long as the source does.
    func releaseDelivery() {
        delivery = nil
    }

    /// Builds playback through the delivery this source was created with.
    ///
    /// There is no second choice here on purpose: a source is one client and
    /// one delivery, and moving on after a failure is the chain's job. That
    /// keeps the order of attempts in the user's settings instead of in a
    /// heuristic nobody can see.
    func deliver(
        _ request: DeliveryRequest,
        completion: @escaping (Result<PreparedPlayback, Error>) -> Void
    ) {
        guard deliveryFactory.canServe(request.info) else {
            AppLog.player(
                "delivery \(deliveryFactory.label): response carries nothing it can serve"
            )
            completion(.failure(Self.deliveryUnavailableError))
            return
        }
        let stream = deliveryFactory.make(
            client: client,
            transport: transport,
            poToken: sabrPoToken,
            visitorData: request.info.visitorData
        )
        if let sabr = stream as? SABRDelivery {
            let videoId = currentVideoId
            sabr.videoId = videoId
            sabr.websiteSession = videoId.flatMap { WebsiteSessionCapture.shared.cachedSession(for: $0) }
            sabr.reloadPlayback = { [weak self, weak sabr] token, done in
                guard let self, let videoId else {
                    done(.failure(SABRError.server("missing video identity for player reload")))
                    return
                }
                if token == SABRFetcher.adRuleRetryToken {
                    WebsiteSessionCapture.shared.fetchNextAdRule(videoId: videoId) { result in
                        switch result {
                        case .success(let session):
                            done(.success((request.info, session.poToken.base64EncodedString(), session)))
                        case .failure(let error):
                            done(.failure(error))
                        }
                    }
                    return
                }
                if token == SABRFetcher.attestationRefreshToken {
                    WebsiteSessionCapture.shared.fetch(videoId: videoId, forceRefresh: true) { result in
                        if case .success(let session) = result {
                            done(.success((request.info, session.poToken.base64EncodedString(), session)))
                        } else {
                            self.refreshRemoteAttestation(videoId: videoId, requestInfo: request.info, completion: done)
                        }
                    }
                    return
                }
                if !token.isEmpty, sabr?.websiteSession != nil {
                    // A real UMP part 46 token: the server wants /player called
                    // again *with* it. Swapping in a fresh website session
                    // alone ignores the token, so the new stream asks for the
                    // same reload again until the retry budget runs out. Use
                    // the token against the TV client instead and retire the
                    // website session; if that fails, fall back to a new one.
                    self.apiClient.fetchReloadedDirectPlayback(
                        videoId: videoId,
                        client: self.client,
                        poToken: self.sabrPoTokenValue,
                        visitorData: request.info.visitorData,
                        reloadPlaybackToken: token,
                        cancellationToken: nil
                    ) { result in
                        switch result {
                        case .success(let info):
                            AppLog.player("sabr reload: using TV player response with server token")
                            sabr?.websiteSession = nil
                            done(.success((info, self.sabrPoTokenValue, nil)))
                        case .failure:
                            WebsiteSessionCapture.shared.fetch(videoId: videoId, forceRefresh: true) { result in
                                switch result {
                                case .success(let session):
                                    done(.success((request.info, session.poToken.base64EncodedString(), session)))
                                case .failure(let error):
                                    done(.failure(error))
                                }
                            }
                        }
                    }
                    return
                }
                if sabr?.websiteSession != nil {
                    WebsiteSessionCapture.shared.fetch(videoId: videoId, forceRefresh: true) { result in
                        switch result {
                        case .success(let session):
                            done(.success((request.info, session.poToken.base64EncodedString(), session)))
                        case .failure(let error):
                            // If the page-bound MWEB session cannot be rebuilt,
                            // fall back to a freshly minted client-bound token
                            // rather than retrying the rejected stream URL.
                            if self.client.poTokenBinding(videoId: videoId) != nil {
                                self.refreshRemoteAttestation(
                                    videoId: videoId, requestInfo: request.info, completion: done
                                )
                            } else {
                                done(.failure(error))
                            }
                        }
                    }
                    return
                }
                if token.isEmpty {
                    // A raw HTTP 403 has no UMP reload token. Invalidate the
                    // rejected PO Token and mint a fresh one before asking
                    // Innertube for a replacement playback URL.
                    if self.client.poTokenBinding(videoId: videoId) != nil {
                        self.refreshRemoteAttestation(
                            videoId: videoId, requestInfo: request.info, completion: done
                        )
                    } else {
                        self.apiClient.fetchDirectPlayback(
                            videoId: videoId,
                            client: self.client,
                            poToken: self.sabrPoTokenValue,
                            cancellationToken: nil
                        ) { result in
                            done(result.map { ($0, self.sabrPoTokenValue, nil) })
                        }
                    }
                } else {
                    self.apiClient.fetchReloadedDirectPlayback(
                        videoId: videoId,
                        client: self.client,
                        poToken: self.sabrPoTokenValue,
                        visitorData: request.info.visitorData,
                        reloadPlaybackToken: token,
                        cancellationToken: nil
                    ) { result in
                        done(result.map { ($0, self.sabrPoTokenValue, nil) })
                    }
                }
            }
        }
        delivery = stream
        let started = CACurrentMediaTime()
        let prepareStream = {
            stream.prepare(request) { result in
                let elapsed = (CACurrentMediaTime() - started) * 1_000
                switch result {
                case .success:
                    AppLog.player(String(
                        format: "delivery %@ ready in %.0f ms", stream.label, elapsed
                    ))
                case .failure(let error):
                    AppLog.player(
                        "delivery \(stream.label) failed (\(error.localizedDescription))"
                    )
                }
                completion(result)
            }
        }
        if let sabr = stream as? SABRDelivery,
           let videoId = currentVideoId,
           sabr.websiteSession == nil {
            // Morphe waits for the website's video-bound SABR session instead
            // of starting with a TV session and hoping the web token arrives later.
            WebsiteSessionCapture.shared.fetch(videoId: videoId) { result in
                switch result {
                case .success(let session):
                    sabr.websiteSession = session
                    AppLog.player("website session ready before SABR startup")
                case .failure(let error):
                    AppLog.player(
                        "website session unavailable; using existing playback client: "
                            + error.localizedDescription
                    )
                }
                prepareStream()
            }
        } else {
            prepareStream()
        }
    }
}


private extension InnertubeVideoSource {
    func refreshRemoteAttestation(
        videoId: String,
        requestInfo: DirectPlaybackInfo,
        completion: @escaping (Result<(DirectPlaybackInfo, String?, WebsiteSessionSnapshot?), Error>) -> Void
    ) {
        guard let binding = client.poTokenBinding(videoId: videoId) else {
            completion(.failure(SABRError.server("this playback client has no attestation binding")))
            return
        }
        poTokenProvider.invalidateToken(identifier: binding, client: client.name)
        poTokenProvider.fetchSessionToken(identifier: binding, client: client.name) { [weak self] result in
            guard let self else { return }
            guard case .success(let token) = result, !token.isEmpty else {
                completion(.failure(SABRError.server("fresh playback attestation token could not be minted")))
                return
            }
            self.sabrPoTokenValue = token
            self.sabrPoToken = SABRDelivery.decodeConfig(token)
            self.apiClient.fetchDirectPlayback(videoId: videoId, client: self.client,
                poToken: token, cancellationToken: nil) { result in
                completion(result.map { ($0, token, nil) })
            }
        }
    }
}
