import Foundation

// MARK: - Playback Recovery

extension PlaybackFacade {
    /// SABR empty-media responses should move to the next configured source.
    func advanceToNextSourceFallback(
        videoId: String,
        cancellationToken: CancellationToken
    ) -> Bool {
        guard let chain = activeChain else {
            return false
        }
        context?.updateStatusLabel("player.status.refreshing".localized)
        advanceChain(chain, videoId: videoId, cancellationToken: cancellationToken)
        return true
    }

    func advanceChain(
        _ chain: FallbackChainSource,
        videoId: String,
        cancellationToken: CancellationToken
    ) {
        chain.advance(videoId: videoId, cancellation: cancellationToken) { [weak self] result in
            DispatchQueue.main.async {
                self?.handlePrepared(result, cancellation: cancellationToken)
            }
        }
    }
}
