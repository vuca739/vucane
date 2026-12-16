import AVKit
import UIKit

// MARK: - Player Observing

extension WatchViewController {
    func startObservingPlayerItem(_ item: AVPlayerItem) {
        statusObservation = item.observe(
            \.status,
            options: [.initial, .new]
        ) { [weak self] observed, _ in
            self?.handlePlayerItemStatusChange(observed)
        }
        addPlayerNotificationObservers(for: item)
    }

    func addPlayerNotificationObservers(
        for item: AVPlayerItem
    ) {
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(playerItemDidFailToPlayToEnd(_:)),
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: item
        )
        nc.addObserver(
            self,
            selector: #selector(playerItemNewErrorLogEntry(_:)),
            name: .AVPlayerItemNewErrorLogEntry,
            object: item
        )
        nc.addObserver(
            self,
            selector: #selector(playerItemPlaybackStalled(_:)),
            name: .AVPlayerItemPlaybackStalled,
            object: item
        )
        nc.addObserver(
            self,
            selector: #selector(playerItemDidPlayToEnd(_:)),
            name: .AVPlayerItemDidPlayToEndTime,
            object: item
        )
    }

    func stopObservingPlayerItem(
        _ item: AVPlayerItem
    ) {
        let nc = NotificationCenter.default
        nc.removeObserver(
            self,
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: item
        )
        nc.removeObserver(
            self,
            name: .AVPlayerItemNewErrorLogEntry,
            object: item
        )
        nc.removeObserver(
            self,
            name: .AVPlayerItemPlaybackStalled,
            object: item
        )
        nc.removeObserver(
            self,
            name: .AVPlayerItemDidPlayToEndTime,
            object: item
        )
        statusObservation?.invalidate()
        statusObservation = nil
    }

    func handlePlayerItemStatusChange(
        _ item: AVPlayerItem
    ) {
        switch item.status {
        case .readyToPlay:
            logReadyToPlay(item)
        case .failed:
            logPlaybackFailure(item)
        case .unknown:
            AppLog.player("player item status unknown")
        @unknown default:
            AppLog.player(
                "player item status unexpected"
            )
        }
    }

    func logReadyToPlay(_ item: AVPlayerItem) {
        if applyRecoverySeekIfNeeded(item) {
            return
        }
        // Not an early return: a switched stream still needs its Now Playing
        // session rebound to the new player below.
        applyResumeSeekIfNeeded()
        let duration = CMTimeGetSeconds(item.duration)
        let tracks = item.tracks
            .map {
                $0.assetTrack?.mediaType.rawValue
                    ?? "?"
            }
            .joined(separator: ",")
        AppLog.player(
            "player item ready:"
                + " duration=\(duration)s"
                + " tracks=[\(tracks)]"
        )
        seekToSavedPositionIfNeeded()
        beginNowPlayingSession(duration: duration)
    }

    private func seekToSavedPositionIfNeeded() {
        guard !didSeekToSavedPosition else {
            return
        }
        didSeekToSavedPosition = true
        guard let player = videoPlayerView?.player else {
            return
        }
        let dur = CMTimeGetSeconds(
            player.currentItem?.duration ?? .zero
        )
        guard let pos = WatchProgressStore.shared.resumeSeconds(
            forVideoId: initialVideo.id, duration: dur
        ) else {
            return
        }
        // The source may already have built the stream at this position
        // (SABR opens at the playhead) — seeking to where playback already
        // stands is a no-op, so this stays unconditional.
        player.seek(
            to: CMTime(
                seconds: pos,
                preferredTimescale: 1_000
            ),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
        AppLog.player(
            "resumed at \(Int(pos))s of \(Int(dur))s"
        )
    }

    func logPlaybackFailure(_ item: AVPlayerItem) {
        let nsError = item.error as NSError?
        let desc = item.error?.localizedDescription
            ?? "unknown"
        let domain = nsError?.domain ?? "nil"
        let code = nsError?.code ?? 0
        AppLog.player(
            "player item FAILED: \(desc)"
                + " domain=\(domain)"
                + " code=\(code)"
        )
        logUnderlyingError(nsError)
        if code == -12_660
            || domain == "CoreMediaErrorDomain" {
            hasSeenPlaybackError = true
            if !isRecoveringPlayback {
                AppLog.player(
                    "player failure — scheduling recovery"
                )
                recoverPlayback()
            }
        }
    }

    func logUnderlyingError(_ nsError: NSError?) {
        guard let underlying = nsError?
            .userInfo[NSUnderlyingErrorKey]
            as? NSError
        else {
            return
        }
        AppLog.player(
            "underlying error:"
                + " \(underlying.domain)"
                + " code=\(underlying.code)"
                + " \(underlying.localizedDescription)"
        )
    }

    @objc
    func playerItemDidFailToPlayToEnd(
        _ note: Notification
    ) {
        let errorKey =
            AVPlayerItemFailedToPlayToEndTimeErrorKey
        let error =
            (note.userInfo?[errorKey] as? Error)?
                .localizedDescription ?? "unknown"
        AppLog.player(
            "player item failed to end: \(error)"
        )
        hasSeenPlaybackError = true
        if !isRecoveringPlayback {
            recoverPlayback()
        }
    }

    /// A stream can stop delivering bytes without producing an HTTP
    /// error-log entry. Give AVPlayer a short window to recover naturally,
    /// then rebuild the source chain at the last known playhead.
    @objc
    func playerItemPlaybackStalled(_ note: Notification) {
        guard let item = note.object as? AVPlayerItem else {
            return
        }
        scheduleStallRecovery(for: item)
    }

    private func scheduleStallRecovery(for item: AVPlayerItem) {
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 8
        ) { [weak self, weak item] in
            guard let self, let item,
                  self.isCurrentStalledItem(item) else {
                return
            }
            AppLog.player(
                "playback stalled for 8s without recovery — rebuilding stream at "
                    + "\(self.lastPlaybackPosition)s"
            )
            self.hasSeenPlaybackError = true
            self.recoverPlayback()
        }
    }

    private func isCurrentStalledItem(_ item: AVPlayerItem) -> Bool {
        guard let player = videoPlayerView?.player else {
            return false
        }
        return player.currentItem === item
            && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            && !item.isPlaybackLikelyToKeepUp
            && !isRecoveringPlayback
    }

    @objc
    func playerItemNewErrorLogEntry(
        _ note: Notification
    ) {
        guard let item = note.object as? AVPlayerItem,
              let last = item.errorLog()?.events.last else {
            AppLog.player("player item new error log entry")
            return
        }
        logPlayerErrorEvent(last)
        recoverForHTTPStatus(last.errorStatusCode, uri: last.uri, item: item)
    }

    private func logPlayerErrorEvent(_ event: AVPlayerItemErrorLogEvent) {
        AppLog.player(
            "player error log:"
                + " domain=\(event.errorDomain),"
                + " code=\(event.errorStatusCode),"
                + " comment=\(event.errorComment ?? "nil"),"
                + " uri=\(event.uri ?? "nil")"
        )
    }

    private func recoverForHTTPStatus(
        _ status: Int,
        uri: String?,
        item: AVPlayerItem
    ) {
        guard shouldRecover(status: status, uri: uri),
              videoPlayerView?.player?.currentItem === item else {
            return
        }
        if status == 403 {
            InnertubeSession.invalidateVisitorIdentity(
                reason: "googlevideo HTTP 403"
            )
        }
        hasSeenPlaybackError = true
        guard !isRecoveringPlayback else {
            return
        }
        AppLog.player(
            "HTTP \(status) on active stream — scheduling recovery"
        )
        recoverPlayback()
    }

    private func shouldRecover(status: Int, uri: String?) -> Bool {
        if status == 403 || status == 410 {
            return true
        }
        let host = URL(string: uri ?? "")?.host?.lowercased()
        return [404, 500, 502, 503, 504].contains(status)
            && (host == "127.0.0.1" || host == "localhost")
    }

    func showPlaybackError(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.playerSpinner.stopAnimating()
            self?.playerStatusLabel.text =
                "player.error.withMessage".localized(with: message)
            self?.playerStatusLabel.textColor =
                .systemRed
        }
    }
}
