import UIKit

// MARK: - Live chat

/// The chat of a live video: a "Chat" button in the action bar (shown only
/// when the watch response exposes a usable live-chat continuation) that
/// opens the chat in the same sliding sheet the comments and queue use.
extension WatchViewController {
    /// Builds the (initially hidden) action-bar item and the panel. Called
    /// once, from `setupActionBar`.
    func setupLiveChat() {
        let item = makeActionItem(
            btn: liveChatButton,
            iconName: "icon_comment",
            staticLabel: "player.livechat.action".localized
        )
        item.isHidden = true
        actionBar.addArrangedSubview(item)
        liveChatActionItem = item
        liveChatButton.addTarget(
            self, action: #selector(liveChatTapped), for: .touchUpInside
        )
        liveChatButton.addTapFeedback()
        makeSheetDraggable(liveChatPanel.sheet)
    }

    /// Checks the watch response once per video. A usable continuation is
    /// authoritative: unlike feed badges, it cannot mistake an ordinary
    /// related video for a live stream. A nil continuation keeps the button
    /// hidden (including streams whose chat is disabled or unavailable).
    func startLiveChatIfAvailable(for video: Video) {
        guard liveChatPreparedVideoId != video.id else {
            return
        }
        stopLiveChat()
        liveChatPreparedVideoId = video.id
        let token = CancellationToken()
        liveChatToken = token
        client.fetchLiveChatContinuation(
            videoId: video.id,
            cancellationToken: token
        ) { [weak self] result in
            DispatchQueue.main.async {
                self?.handleLiveChatAvailability(
                    result, videoId: video.id, token: token
                )
            }
        }
    }

    private func handleLiveChatAvailability(
        _ result: Result<String?, Error>,
        videoId: String,
        token: CancellationToken
    ) {
        guard initialVideo.id == videoId,
              liveChatPreparedVideoId == videoId,
              liveChatToken === token,
              !token.isCancelled
        else {
            return
        }
        liveChatToken = nil
        switch result {
        case .success(let continuation):
            showLiveChatIfAvailable(continuation, videoId: videoId)
        case .failure(let error):
            hideLiveChat(
                videoId: videoId,
                reason: "availability check failed: \(error)"
            )
        }
    }

    private func showLiveChatIfAvailable(
        _ continuation: String?,
        videoId: String
    ) {
        guard let continuation, !continuation.isEmpty else {
            hideLiveChat(videoId: videoId, reason: "no chat continuation")
            return
        }
        liveChatPanel.prepare(videoId: videoId)
        liveChatPanel.applyTheme(ThemeManager.shared)
        liveChatActionItem?.isHidden = false
        AppLog.player("liveChat: \(videoId) chat continuation confirmed")
    }

    private func hideLiveChat(videoId: String, reason: String) {
        liveChatPanel.reset()
        liveChatActionItem?.isHidden = true
        AppLog.player("liveChat: \(videoId) \(reason)")
    }

    /// Removes every trace of the chat — a new video, or leaving the screen.
    func stopLiveChat() {
        liveChatToken?.cancel()
        liveChatToken = nil
        liveChatPreparedVideoId = nil
        liveChatPanel.reset()
        liveChatActionItem?.isHidden = true
        if presentedSheet == .liveChat {
            collapseSheet()
        }
    }

    @objc
    func liveChatTapped() {
        if presentedSheet == .liveChat {
            collapseSheet()
            return
        }
        liveChatPanel.applyTheme(ThemeManager.shared)
        liveChatPanel.loadIfNeeded()
        presentSheet(.liveChat, content: liveChatPanel.sheet)
    }
}
