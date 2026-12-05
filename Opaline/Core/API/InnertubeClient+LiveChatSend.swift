import Foundation

// MARK: - Sending

extension InnertubeClient {
    static func parseLiveChatSendParams(_ root: [String: Any]) -> String? {
        let params = root.digString(
            "continuationContents",
            "liveChatContinuation",
            "actionPanel",
            "liveChatMessageInputRenderer",
            "sendButton",
            "buttonRenderer",
            "serviceEndpoint",
            "sendLiveChatMessageEndpoint",
            "params"
        )
        return params?.isEmpty == false ? params : nil
    }

    private func liveChatAuthHeaders(token: String) -> [String: String] {
        var headers = liveChatHeaders
        headers[HTTPHeader.authorization] = "Bearer \(token)"
        return headers
    }

    /// The `params` that address a post to this chat. Only a signed-in
    /// viewer is offered a send button, so this asks for the first page again
    /// with the account's token; the anonymous polling is left untouched.
    func fetchLiveChatSendParams(
        continuation: String,
        cancellationToken: CancellationToken? = nil,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        OAuthClient.shared.validToken { [weak self] result in
            guard let self else {
                return
            }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let token):
                var body = self.webContext
                body["continuation"] = continuation
                self.execute(
                    urlString: "\(self.baseURL)/live_chat/get_live_chat",
                    body: body,
                    headers: self.liveChatAuthHeaders(token: token),
                    cancellationToken: cancellationToken,
                    logTag: "liveChatSendParams"
                ) { json -> String? in
                    Self.parseLiveChatSendParams(json)
                } completion: { completion($0) }
            }
        }
    }

    func sendLiveChatMessage(
        params: String,
        text: String,
        cancellationToken: CancellationToken? = nil,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        OAuthClient.shared.validToken { [weak self] result in
            guard let self else {
                return
            }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let token):
                var body = self.webContext
                body["params"] = params
                body["clientMessageId"] = UUID().uuidString
                body["richMessage"] = ["textSegments": [["text": text]]]
                self.execute(
                    urlString: "\(self.baseURL)\(InnertubeEndpoint.liveChatSend)",
                    body: body,
                    headers: self.liveChatAuthHeaders(token: token),
                    cancellationToken: cancellationToken,
                    logTag: "liveChatSend"
                ) { json -> Void? in
                    json["error"] == nil ? () : nil
                } completion: { completion($0) }
            }
        }
    }
}
