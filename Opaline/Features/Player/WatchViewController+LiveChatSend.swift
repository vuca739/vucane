import UIKit

// MARK: - Posting to the chat

extension WatchViewController {
    /// Asks, once per chat, whether this viewer may post: only a signed-in
    /// account is offered a send button, and the answer carries the `params`
    /// every post needs. The "Message" button appears only on a yes.
    func prepareLiveChatSending(continuation: String) {
        liveChatSendParams = nil
        liveChatPanel.setComposeAvailable(false)
        liveChatPanel.onCompose = { [weak self] in
            self?.presentLiveChatCompose()
        }
        guard OAuthClient.shared.isSignedIn else {
            AppLog.player("liveChat: not signed in, sending is off")
            return
        }
        let token = CancellationToken()
        liveChatSendToken = token
        client.fetchLiveChatSendParams(
            continuation: continuation, cancellationToken: token
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !token.isCancelled else {
                    return
                }
                switch result {
                case .success(let params):
                    self.liveChatSendParams = params
                    self.liveChatPanel.setComposeAvailable(true)
                case .failure(let error):
                    AppLog.player("liveChat: sending unavailable: \(error)")
                }
            }
        }
    }

    func presentLiveChatCompose() {
        guard let params = liveChatSendParams else {
            return
        }
        let alert = UIAlertController(
            title: "player.livechat.compose.title".localized,
            message: nil,
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = "player.livechat.compose.placeholder".localized
            field.returnKeyType = .send
        }
        alert.addAction(UIAlertAction(
            title: "common.cancel".localized,
            style: .cancel
        ))
        alert.addAction(UIAlertAction(
            title: "player.livechat.compose.send".localized,
            style: .default
        ) { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text ?? ""
            self?.sendLiveChat(text, params: params)
        })
        present(alert, animated: true)
    }

    /// YouTube caps a chat message at 200 characters.
    private func sendLiveChat(_ raw: String, params: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = String(trimmed.prefix(200))
        guard !text.isEmpty else {
            return
        }
        client.sendLiveChatMessage(
            params: params, text: text, cancellationToken: nil
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard case .failure(let error) = result else {
                    return
                }
                AppLog.player("liveChat: send failed: \(error)")
                self?.liveChatPanel.setStatus(
                    "player.livechat.sendFailed".localized
                )
            }
        }
    }
}
