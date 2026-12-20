import AVKit
import UIKit

// MARK: - Player Error Recovery

extension WatchViewController {
    func handleRecoverablePlayerError(
        statusCode: Int,
        comment: String,
        sourceName: String
    ) {
        let isLoopbackMedia404 = comment.localizedCaseInsensitiveContains(
            "HTTP 404: File Not Found"
        )
        let isSABRUnavailable = sourceName.lowercased().contains("sabr")
            && statusCode == 503
        guard shouldRecoverPlayback(
            for: statusCode,
            comment: comment,
            sourceName: sourceName
        ) || isLoopbackMedia404 else {
            return
        }
        hasSeenPlaybackError = true
        guard !isRecoveringPlayback else {
            return
        }

        if isSABRUnavailable {
            AppLog.player(
                "SABR upstream segment unavailable — refreshing player response; "
                    + "source=\(sourceName.isEmpty ? "unknown" : sourceName), status=\(statusCode)"
            )
            // The same client gets a fresh /player response on recovery; the
            // watch controller preserves lastPlaybackPosition for the new item.
            recoverPlayback()
            return
        }

        AppLog.player(
            "stream error detected — refreshing playback source; "
                + "source=\(sourceName.isEmpty ? "unknown" : sourceName), status=\(statusCode)"
        )
        recoverPlayback()
    }

    private func shouldRecoverPlayback(
        for statusCode: Int,
        comment: String,
        sourceName: String
    ) -> Bool {
        // AVPlayer reports failures from the local media server as error-log
        // status codes. Refresh the source for transient HTTP failures too;
        // PlaybackFacade bounds the recovery streak to two attempts.
        let isTransientHTTPFailure = [
            403, 408, 425, 429, 500, 502, 503, 504
        ].contains(statusCode)
        if isTransientHTTPFailure {
            return true
        }
        let isSABR = sourceName.lowercased().contains("sabr")
        let reportsHTTP404 = statusCode == 404
            || comment.localizedCaseInsensitiveContains("HTTP 404")
        return isSABR && reportsHTTP404
    }
}
