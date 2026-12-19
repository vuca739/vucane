import AVKit
import UIKit

// MARK: - Player Error Recovery

extension WatchViewController {
    func handleRecoverablePlayerError(
        statusCode: Int,
        comment: String,
        sourceName: String
    ) {
        guard shouldRecoverPlayback(
            for: statusCode,
            comment: comment,
            sourceName: sourceName
        ) else {
            return
        }
        hasSeenPlaybackError = true
        guard !isRecoveringPlayback else {
            return
        }
        let isSABRHTTP404 = sourceName.lowercased().contains("sabr")
            && (statusCode == 404
                || comment.localizedCaseInsensitiveContains("HTTP 404"))
        let message = isSABRHTTP404
            ? "SABR returned no media — advancing to fallback source"
            : "stream error detected — refreshing playback source"
        AppLog.player(message)
        recoverPlayback(advanceToNextSource: isSABRHTTP404)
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
