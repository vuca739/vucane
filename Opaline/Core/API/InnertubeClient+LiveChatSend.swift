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

    /// The account's token is a television's, so the request has to name a
    /// television too; a web client presenting it is refused with a 400.
    private func liveChatAuthHeaders(token: String) -> [String: String] {
        [
            HTTPHeader.contentType: HTTPHeaderValue.contentTypeJSON,
            HTTPHeader.authorization: "Bearer \(token)",
            HTTPHeader.xYoutubeClientName: "7",
            HTTPHeader.xYoutubeClientVersion: TVClient().version
        ]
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
                var body = self.tvContext
                body["continuation"] = continuation
                self.execute(
                    urlString: "\(self.baseURL)/live_chat/get_live_chat",
                    body: body,
                    headers: self.liveChatAuthHeaders(token: token),
                    cancellationToken: cancellationToken,
                    logTag: "liveChatSendParams"
                ) { json -> String? in
                    let params = Self.parseLiveChatSendParams(json)
                    if params == nil {
                        let keys = json.keys.sorted()
                        AppLog.innertube("liveChatSendParams: no params, keys=\(keys)")
                    }
                    return params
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
                var body = self.tvContext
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
