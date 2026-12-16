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

    /// Offers the chat button when the video is live. No request is made
    /// until the viewer opens the chat.
    func startLiveChatIfAvailable(for video: Video) {
        guard video.isLive || initialVideo.isLive else {
            stopLiveChat()
            AppLog.player("liveChat: \(video.id) is not marked live, skipped")
            return
        }
        guard liveChatPreparedVideoId != video.id else {
            return
        }
        stopLiveChat()
        liveChatPreparedVideoId = video.id
        liveChatPanel.prepare(videoId: video.id)
        liveChatPanel.applyTheme(ThemeManager.shared)
        liveChatActionItem?.isHidden = false
    }

    /// Removes every trace of the chat — a new video, or leaving the screen.
    func stopLiveChat() {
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
