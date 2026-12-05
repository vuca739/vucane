import UIKit

// MARK: - Live chat

/// The chat of a live video: a "Chat" button in the action bar (shown only
/// when the video has one) that opens the chat in the same sliding sheet the
/// comments and the queue use.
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

    /// Looks for a chat when the video is live. Cheap for everything else:
    /// no request at all.
    func startLiveChatIfAvailable(for video: Video) {
        stopLiveChat()
        guard video.isLive || initialVideo.isLive else {
            AppLog.player("liveChat: \(video.id) is not marked live, skipped")
            return
        }
        let videoId = video.id
        let token = CancellationToken()
        liveChatToken = token
        client.fetchLiveChatContinuation(
            videoId: videoId, cancellationToken: token
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard !token.isCancelled else {
                    return
                }
                self?.handleLiveChatLookup(result, videoId: videoId)
            }
        }
    }

    private func handleLiveChatLookup(
        _ result: Result<String?, Error>,
        videoId: String
    ) {
        guard initialVideo.id == videoId else {
            return
        }
        switch result {
        case .failure(let error):
            AppLog.player("liveChat: lookup failed for \(videoId): \(error)")
        case .success(let continuation):
            guard let continuation, !continuation.isEmpty else {
                AppLog.player("liveChat: no chat found for \(videoId)")
                return
            }
            beginLiveChat(continuation: continuation)
        }
    }

    private func beginLiveChat(continuation: String) {
        liveChatPanel.reset()
        liveChatPanel.applyTheme(ThemeManager.shared)
        liveChatPanel.setStatus("player.livechat.connecting".localized)
        liveChatActionItem?.isHidden = false
        prepareLiveChatSending(continuation: continuation)
        liveChatService.startPolling(
            initialContinuation: continuation,
            onMessages: { [weak self] messages in
                self?.liveChatPanel.setStatus("player.livechat.title".localized)
                self?.liveChatPanel.appendMessages(messages)
            },
            onEnded: { [weak self] in
                self?.liveChatPanel.setStatus("player.livechat.ended".localized)
            },
            onFailed: { [weak self] in
                self?.liveChatPanel.setStatus("player.livechat.failed".localized)
            }
        )
    }

    /// Stops polling and removes every trace of the chat — a new video, or
    /// leaving the screen.
    func stopLiveChat() {
        liveChatToken?.cancel()
        liveChatToken = nil
        liveChatService.stop()
        liveChatSendToken?.cancel()
        liveChatSendToken = nil
        liveChatSendParams = nil
        liveChatPanel.setComposeAvailable(false)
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
        presentSheet(.liveChat, content: liveChatPanel.sheet)
    }
}
