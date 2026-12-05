import Foundation

// MARK: - Sending

extension InnertubeClient {
    static func parseLiveChatSendParams(_ root: [String: Any]) -> String? {
        let params = findSendEndpointParams(in: root, depth: 0)
        return params?.isEmpty == false ? params : nil
    }

    /// The send button's address can sit under `actionPanel` or elsewhere
    /// depending on the client, so look for the endpoint itself.
    private static func findSendEndpointParams(in value: Any, depth: Int) -> String? {
        guard depth < 14 else {
            return nil
        }
        if let dict = value as? [String: Any] {
            if let endpoint = dict["sendLiveChatMessageEndpoint"] as? [String: Any],
               let params = endpoint["params"] as? String {
                return params
            }
            for child in dict.values {
                if let found = findSendEndpointParams(in: child, depth: depth + 1) {
                    return found
                }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let found = findSendEndpointParams(in: child, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }

    private static func describeChatContinuation(_ root: [String: Any]) -> String {
        let live = root.digDict("continuationContents", "liveChatContinuation")
        let keys = live?.keys.sorted() ?? []
        let panel = live?.digDict("actionPanel")?.keys.sorted() ?? []
        return "continuation keys=\(keys) actionPanel=\(panel)"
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
                        let info = Self.describeChatContinuation(json)
                        AppLog.innertube("liveChatSendParams: no params, \(info)")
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
