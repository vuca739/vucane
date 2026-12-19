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
        let isSABRHTTP404 = (sourceName.lowercased().contains("sabr") || isLoopbackMedia404)
            && (statusCode == 404 || isLoopbackMedia404)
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

        if isSABRHTTP404 {
            AppLog.player(
                "SABR local segment 404 — advancing to next source; "
                    + "source=\(sourceName.isEmpty ? "unknown" : sourceName), status=\(statusCode)"
            )
            // A loopback 404 means SABR failed to supply the requested media,
            // not that the player response merely needs a fresh URL. Retrying
            // the same SABR session repeats the same empty segment; move on
            // while recoverPlayback preserves the current playhead.
            recoverPlayback(advanceToNextSource: true)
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
        if statusCode == 403 {
            return true
        }
        let isSABR = sourceName.lowercased().contains("sabr")
        let reportsHTTP404 = statusCode == 404
            || comment.localizedCaseInsensitiveContains("HTTP 404")
        return isSABR && reportsHTTP404
    }
}
