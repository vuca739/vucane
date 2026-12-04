import Foundation

/// What the watch page says about a live chat: the token that opens it, or
/// nil when the video has none (not live, chat off, or a replay).
struct LiveChatEntry {
    let continuation: String?
}

// MARK: - Live chat requests

extension InnertubeClient {
    private var liveChatHeaders: [String: String] {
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
            logTag: "liveChat"
        ) { json -> LiveChatBatch? in
            Self.parseLiveChatBatch(json)
        } completion: { completion($0) }
    }
}

// MARK: - Parsing

extension InnertubeClient {
    static func parseLiveChatEntry(_ json: [String: Any]) -> LiveChatEntry? {
        let renderer = json.digDict(
            "contents", "twoColumnWatchNextResults",
            "conversationBar", "liveChatRenderer"
        )
        // A replay is read through another endpoint; not handled here.
        guard let renderer, renderer["isReplay"] as? Bool != true else {
            return LiveChatEntry(continuation: nil)
        }
        let token = renderer.digString(
            "continuations", 0, "reloadContinuationData", "continuation"
        )
        return LiveChatEntry(continuation: token)
    }

    static func parseLiveChatBatch(_ root: [String: Any]) -> LiveChatBatch? {
        let live = root.digDict("continuationContents", "liveChatContinuation")
        var next: String?
        var interval: TimeInterval = 1.5
        for item in live?["continuations"] as? [[String: Any]] ?? [] {
            let data = (item["timedContinuationData"] as? [String: Any])
                ?? (item["invalidationContinuationData"] as? [String: Any])
            guard let data else {
                continue
            }
            next = data["continuation"] as? String
            if let ms = (data["timeoutMs"] as? NSNumber)?.doubleValue {
                interval = ms / 1000
            }
            break
        }
        var messages: [LiveChatMessage] = []
        for action in live?["actions"] as? [[String: Any]] ?? [] {
            guard let item = action.digDict("addChatItemAction", "item") else {
                continue
            }
            if let text = item["liveChatTextMessageRenderer"] as? [String: Any],
               let msg = liveChatText(text) {
                messages.append(msg)
            } else if let paid = item["liveChatPaidMessageRenderer"] as? [String: Any],
                      let msg = liveChatPaid(paid) {
                messages.append(msg)
            }
        }
        return LiveChatBatch(
            messages: messages,
            nextContinuation: next,
            pollIntervalSeconds: interval
        )
    }

    private static func liveChatText(_ r: [String: Any]) -> LiveChatMessage? {
        let body = liveChatRuns(r["message"]) ?? ""
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        let hasBadge = (r["authorBadges"] as? [[String: Any]])?.isEmpty == false
        return LiveChatMessage(
            id: r["id"] as? String ?? UUID().uuidString,
            author: liveChatRuns(r["authorName"]) ?? "?",
            message: body,
            timestampText: liveChatRuns(r["timestampText"]),
            badgeText: hasBadge ? "★" : nil,
            isMemberOrMod: hasBadge
        )
    }

    private static func liveChatPaid(_ r: [String: Any]) -> LiveChatMessage? {
        let amount = liveChatRuns(r["purchaseAmountText"]) ?? ""
        let body = liveChatRuns(r["message"]) ?? ""
        let text = amount.isEmpty ? body : "[\(amount)] \(body)"
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return LiveChatMessage(
            id: r["id"] as? String ?? UUID().uuidString,
            author: liveChatRuns(r["authorName"]) ?? "?",
            message: text,
            timestampText: liveChatRuns(r["timestampText"]),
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
        let joined = runs.compactMap { run -> String? in
            if let text = run["text"] as? String {
                return text
            }
            let emoji = run["emoji"] as? [String: Any]
            return (emoji?["shortcuts"] as? [String])?.first
                ?? emoji?["emojiId"] as? String
        }.joined()
        return joined.isEmpty ? nil : joined
    }
}
