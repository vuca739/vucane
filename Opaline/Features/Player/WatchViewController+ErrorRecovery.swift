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
            ? "SABR returned no media — refreshing player response and session"
            : "stream error detected — refreshing playback source"
        AppLog.player(message)

        // First recovery rebuilds the player response and the SABR session.
        // Only a repeated failure spends the next source in the configured
        // chain. Advancing immediately can land on Android progressive even
        // when that response has no progressive URL at all.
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
