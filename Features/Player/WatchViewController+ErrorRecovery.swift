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
        if statusCode == 403 || statusCode == 503 {
            return true
        }
        let isSABR = sourceName.lowercased().contains("sabr")
        let reportsHTTP404 = statusCode == 404
            || comment.localizedCaseInsensitiveContains("HTTP 404")
        return isSABR && reportsHTTP404
    }
}
