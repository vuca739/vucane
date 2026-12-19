import Foundation

/// What the watch page says about a live chat: the token that opens it, or
/// nil when the video has none (not live, chat off, or a replay).
struct LiveChatEntry {
    let continuation: String?
}

// MARK: - Live chat requests

extension InnertubeClient {
    var liveChatHeaders: [String: String] {
        [
            HTTPHeader.contentType: HTTPHeaderValue.contentTypeJSON,
            HTTPHeader.xYoutubeClientName:
                InnertubeContexts.webClientHeaderName,
            HTTPHeader.xYoutubeClientVersion:
                InnertubeContexts.webClientVersion
        ]
    }

    /// The WEB `next` response carries `conversationBar.liveChatRenderer`;
    /// the TV one the watch page uses does not, so this is its own call.
    func fetchLiveChatContinuation(
        videoId: String,
        cancellationToken: CancellationToken? = nil,
        completion: @escaping (Result<String?, Error>) -> Void
    ) {
        var body = webContext
        body["videoId"] = videoId
        execute(
            urlString: "\(baseURL)\(InnertubeEndpoint.next)",
            body: body,
            headers: liveChatHeaders,
            cancellationToken: cancellationToken,
            sendsCookies: false,
            logTag: "liveChatEntry(\(videoId))"
        ) { json -> LiveChatEntry? in
            Self.parseLiveChatEntry(json)
        } completion: { result in
            completion(result.map { $0.continuation })
        }
    }

    func fetchLiveChat(
        continuation: String,
        cancellationToken: CancellationToken? = nil,
        completion: @escaping (Result<LiveChatBatch, Error>) -> Void
    ) {
        var body = webContext
        body["continuation"] = continuation
        execute(
            urlString: "\(baseURL)/live_chat/get_live_chat",
            body: body,
            headers: liveChatHeaders,
            cancellationToken: cancellationToken,
            sendsCookies: false,
            logTag: "liveChat"
        ) { json -> LiveChatBatch? in
            Self.parseLiveChatBatch(json)
        } completion: { completion($0) }
    }
}

// MARK: - Parsing

extension InnertubeClient {
    static func parseLiveChatEntry(_ json: [String: Any]) -> LiveChatEntry? {
        let direct = json.digDict(
            "contents",
            "twoColumnWatchNextResults",
            "conversationBar",
            "liveChatRenderer"
        )
        guard let renderer = direct ?? findLiveChatRenderer(in: json) else {
            AppLog.innertube(
                "liveChatEntry: no liveChatRenderer, keys \(json.keys.sorted())"
            )
            return LiveChatEntry(continuation: nil)
        }
        // A replay is read through another endpoint; not handled here.
        guard renderer["isReplay"] as? Bool != true else {
            AppLog.innertube("liveChatEntry: the chat is a replay")
            return LiveChatEntry(continuation: nil)
        }
        let token = liveChatEntryToken(in: renderer)
        let state = token == nil ? "missing" : "found"
        AppLog.innertube("liveChatEntry: token \(state)")
        return LiveChatEntry(continuation: token)
    }

    /// The token that opens the chat, whichever kind the server sent.
    private static func liveChatEntryToken(
        in renderer: [String: Any]
    ) -> String? {
        let items = renderer["continuations"] as? [[String: Any]] ?? []
        let keys = [
            "reloadContinuationData",
            "timedContinuationData",
            "invalidationContinuationData"
        ]
        for item in items {
            for key in keys {
                let data = item[key] as? [String: Any]
                if let token = data?["continuation"] as? String,
                   !token.isEmpty {
                    return token
                }
            }
        }
        return nil
    }

    /// A bounded search for the chat, for when YouTube moves it out of
    /// `conversationBar`.
    private static func findLiveChatRenderer(
        in node: Any,
        depth: Int = 0
    ) -> [String: Any]? {
        guard depth < 8 else {
            return nil
        }
        let children: [Any]
        if let dict = node as? [String: Any] {
            if let found = dict["liveChatRenderer"] as? [String: Any] {
                return found
            }
            children = Array(dict.values)
        } else if let array = node as? [Any] {
            children = array
        } else {
            return nil
        }
        for child in children {
            if let found = findLiveChatRenderer(in: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    static func parseLiveChatBatch(_ root: [String: Any]) -> LiveChatBatch? {
        let live = root.digDict("continuationContents", "liveChatContinuation")
        let next = liveChatNext(live?["continuations"] as? [[String: Any]] ?? [])
        let actions = live?["actions"] as? [[String: Any]] ?? []
        return LiveChatBatch(
            messages: actions.compactMap { liveChatMessage(from: $0) },
            nextContinuation: next.token,
            pollIntervalSeconds: next.interval
        )
    }

    /// The token for the next poll and how long the server asks to wait.
    private static func liveChatNext(
        _ continuations: [[String: Any]]
    ) -> (token: String?, interval: TimeInterval) {
        for item in continuations {
            let data = (item["timedContinuationData"] as? [String: Any])
                ?? (item["invalidationContinuationData"] as? [String: Any])
            guard let data else {
                continue
            }
            let millis = data["timeoutMs"] as? Double ?? 1_500
            return (data["continuation"] as? String, millis / 1_000)
        }
        return (nil, 1.5)
    }

    private static func liveChatMessage(
        from action: [String: Any]
    ) -> LiveChatMessage? {
        guard let item = action.digDict("addChatItemAction", "item") else {
            return nil
        }
        if let text = item["liveChatTextMessageRenderer"] as? [String: Any] {
            return liveChatText(text)
        }
        if let paid = item["liveChatPaidMessageRenderer"] as? [String: Any] {
            return liveChatPaid(paid)
        }
        return nil
    }

    private static func liveChatText(
        _ renderer: [String: Any]
    ) -> LiveChatMessage? {
        let body = liveChatRuns(renderer["message"]) ?? ""
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        let badges = renderer["authorBadges"] as? [[String: Any]]
        let hasBadge = badges?.isEmpty == false
        return LiveChatMessage(
            id: renderer["id"] as? String ?? UUID().uuidString,
            author: liveChatRuns(renderer["authorName"]) ?? "?",
            message: body,
            timestampText: liveChatRuns(renderer["timestampText"]),
            badgeText: hasBadge ? "★" : nil,
            isMemberOrMod: hasBadge
        )
    }

    private static func liveChatPaid(
        _ renderer: [String: Any]
    ) -> LiveChatMessage? {
        let amount = liveChatRuns(renderer["purchaseAmountText"]) ?? ""
        let body = liveChatRuns(renderer["message"]) ?? ""
        let text = amount.isEmpty ? body : "[\(amount)] \(body)"
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return LiveChatMessage(
            id: renderer["id"] as? String ?? UUID().uuidString,
            author: liveChatRuns(renderer["authorName"]) ?? "?",
            message: text,
            timestampText: liveChatRuns(renderer["timestampText"]),
            badgeText: "SUPER",
            isMemberOrMod: true
        )
    }

    private static func liveChatRuns(_ node: Any?) -> String? {
        guard let dict = node as? [String: Any] else {
            return nil
        }
        if let simple = dict["simpleText"] as? String {
            return simple
        }
        let runs = dict["runs"] as? [[String: Any]] ?? []
        let pieces = runs.compactMap { liveChatRun($0) }
        let joined = pieces.joined()
        return joined.isEmpty ? nil : joined
    }

    private static func liveChatRun(_ run: [String: Any]) -> String? {
        if let text = run["text"] as? String {
            return text
        }
        let emoji = run["emoji"] as? [String: Any]
        return (emoji?["shortcuts"] as? [String])?.first
            ?? emoji?["emojiId"] as? String
    }
}
