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
            selector: #selector(playerItemDidPlayToEnd(_:)),
            name: .AVPlayerItemDidPlayToEndTime,
            object: item
        )
        nc.addObserver(
            self,
            selector: #selector(playerItemPlaybackStalled(_:)),
            name: .AVPlayerItemPlaybackStalled,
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
            name: .AVPlayerItemDidPlayToEndTime,
            object: item
        )
        nc.removeObserver(
            self,
            name: .AVPlayerItemPlaybackStalled,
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
        let underlying = nsError?.userInfo[NSUnderlyingErrorKey] as? NSError
        // AVPlayer reports this media-data failure as -11828, while older
        // devices expose the decoder's OSStatus -12847 underneath it. This
        // item never reaches readyToPlay, so the normal error-log recovery
        // callback cannot advance the source chain on its own.
        let isMediaDataLoadFailure = domain == AVFoundationErrorDomain
            && code == -11_828
        let isDecoderBadData = underlying?.domain == NSOSStatusErrorDomain
            && underlying?.code == -12_847
        if code == -12_660
            || domain == "CoreMediaErrorDomain"
            || isMediaDataLoadFailure
            || isDecoderBadData {
            hasSeenPlaybackError = true
            // The failing item did not become ready, so release the recovery
            // gate and let the bounded chain move on to a different source.
            isRecoveringPlayback = false
            pendingRecoverySeek = false
            AppLog.player(
                "player failure — advancing playback source; "
                    + "mediaData=\(isMediaDataLoadFailure), decoderBadData=\(isDecoderBadData)"
            )
            recoverPlayback(advanceToNextSource: true)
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

    @objc
    func playerItemPlaybackStalled(_ note: Notification) {
        guard let item = note.object as? AVPlayerItem else {
            return
        }
        AppLog.player("player item stalled — waiting before recovery")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak item] in
            guard let self,
                  let item,
                  self.videoPlayerView?.player?.currentItem === item,
                  self.videoPlayerView?.player?.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                  !self.isRecoveringPlayback,
                  !self.hasSeenPlaybackError else {
                return
            }
            self.hasSeenPlaybackError = true
            AppLog.player("player stall persisted for 5s — refreshing playback source")
            self.recoverPlayback()
        }
    }

    @objc
    func playerItemNewErrorLogEntry(
        _ note: Notification
    ) {
        guard let item =
            note.object as? AVPlayerItem,
            let events = item.errorLog()?.events,
            let last = events.last
        else {
            AppLog.player(
                "player item new error log entry"
            )
            return
        }
        let comment = last.errorComment ?? "nil"
        let uri = last.uri ?? "nil"
        AppLog.player(
            "player error log:"
                + " domain=\(last.errorDomain),"
                + " code=\(last.errorStatusCode),"
                + " comment=\(comment),"
                + " uri=\(uri)"
        )
        let sourceName = playbackFacade.activeChain?.active?.name ?? ""
        handleRecoverablePlayerError(
            statusCode: last.errorStatusCode,
            comment: comment,
            sourceName: sourceName
        )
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
