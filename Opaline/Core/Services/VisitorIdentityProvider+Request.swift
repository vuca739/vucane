import Foundation

private extension VisitorIdentityProvider {
    func makeRequest(
        for client: PlaybackClient,
        authorization: String?
    ) -> HTTPRequest? {
        guard let url = visitorIdentityURL(for: client),
              let body = visitorIdentityBody(for: client) else {
            return nil
        }
        return HTTPRequest(
            method: .post,
            url: url,
            headers: visitorIdentityHeaders(
                for: client,
                authorization: authorization
            ),
            body: body,
            timeout: 5,
            sendsCookies: false,
            isPlayback: true
        )
    }

    func visitorIdentityURL(for client: PlaybackClient) -> URL? {
        // TVHTML5 does not support /visitor_id; Morphe uses /guide instead.
        let endpoint = client.name == "TVHTML5" ? "guide" : "visitor_id"
        let urlString = "\\(AppURLs.YouTube.innertube)/\\(endpoint)"
            + "?prettyPrint=false&fields=responseContext.visitorData"
        return URL(string: urlString)
    }

    func visitorIdentityBody(for client: PlaybackClient) -> Data? {
        var clientContext: [String: Any] = [
            "clientName": client.name,
            "clientVersion": client.version,
            "hl": "en-GB",
            "gl": "GB",
            "utcOffsetMinutes": 0
        ]
        if let context = client.innertubeContext["client"] as? [String: Any],
           let platform = context["platform"] {
            clientContext["platform"] = platform
        }
        let bodyObject: [String: Any] = [
            "context": [
                "client": clientContext,
                "request": ["useSsl": true],
                "user": ["lockedSafetyMode": false]
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: bodyObject)
    }

    func visitorIdentityHeaders(
        for client: PlaybackClient,
        authorization: String?
    ) -> [String: String] {
        var headers = [
            HTTPHeader.acceptLanguage: "en-GB, en;q=0.9",
            HTTPHeader.contentType: HTTPHeaderValue.contentTypeJSON,
            HTTPHeader.userAgent: client.userAgent,
            HTTPHeader.xYoutubeClientName: client.headerName,
            HTTPHeader.xYoutubeClientVersion: client.version
        ]
        if let authorization, !authorization.isEmpty {
            headers[HTTPHeader.authorization] = "Bearer \\(authorization)"
        }
        return headers
    }

    func parseVisitorData(
        _ result: Result<HTTPResponse, Error>
    ) -> String? {
        switch result {
        case .failure(let error):
            AppLog.innertube(
                "visitor identity request failed: \\(error.localizedDescription)"
            )
            return nil
        case .success(let response):
            guard response.status == 200 else {
                AppLog.innertube(
                    "visitor identity endpoint HTTP \\(response.status)"
                )
                return nil
            }
            guard
                let object = (try? JSONSerialization.jsonObject(with: response.data))
                    as? [String: Any],
                let context = object["responseContext"] as? [String: Any],
                let value = context["visitorData"] as? String,
                !value.isEmpty
            else {
                AppLog.innertube("visitor identity response omitted visitorData")
                return nil
            }
            return value
        }
    }
}
