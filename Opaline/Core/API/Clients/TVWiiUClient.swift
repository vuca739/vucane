import Foundation

/// Morphe's secondary TV SABR identity. It keeps the same TV client version
/// and OAuth/PO-token binding, but presents a Wii U device profile so the
/// stream server can issue a separate playback session when the primary TV
/// profile is refused.
struct TVWiiUClient: PlaybackClient {
    private static let wiiUUserAgent =
        "Mozilla/5.0 (Nintendo WiiU) AppleWebKit/534.52 "
            + "(KHTML, like Gecko) NX/2.1.0.8.23 "
            + "NintendoBrowser/1.1.0.7579.EU"

    private let tv = TVClient()

    var name: String { tv.name }
    var visitorIdentityKey: String { "TVHTML5_WIIU" }
    var version: String { tv.version }
    var headerName: String { tv.headerName }
    var userAgent: String { Self.wiiUUserAgent }
    var playerURL: String { tv.playerURL }
    var authorization: PlaybackAuthorization { tv.authorization }
    var sendsCookies: Bool { tv.sendsCookies }
    var needsSignatureSolver: Bool { tv.needsSignatureSolver }
    var listsAudioTracks: Bool { tv.listsAudioTracks }

    var innertubeContext: [String: Any] {
        var context = tv.innertubeContext
        applyDeviceProfile(to: &context)
        return context
    }

    func decoratePlayerBody(_ body: inout [String: Any]) {
        tv.decoratePlayerBody(&body)
        guard var context = body["context"] as? [String: Any] else {
            return
        }
        applyDeviceProfile(to: &context)
        body["context"] = context
    }

    func apiHeaders(token: String, visitorData: String?) -> [String: String] {
        var headers = tv.apiHeaders(token: token, visitorData: visitorData)
        headers[HTTPHeader.userAgent] = userAgent
        return headers
    }

    func streamHeaders(visitorData: String?) -> [String: String] {
        var headers = tv.streamHeaders(visitorData: visitorData)
        headers[HTTPHeader.userAgent] = userAgent
        return headers
    }

    func directURL(baseURL: URL, poToken: String?) -> URL {
        tv.directURL(baseURL: baseURL, poToken: poToken)
    }

    func poTokenBinding(videoId: String) -> String? {
        tv.poTokenBinding(videoId: videoId)
    }

    func sabrClientInfo() -> Data {
        tv.sabrClientInfo()
    }

    func sabrAbrState(_ state: SABRPlayerState) -> Data {
        tv.sabrAbrState(state)
    }

    private func applyDeviceProfile(to context: inout [String: Any]) {
        guard var client = context["client"] as? [String: Any] else {
            return
        }
        client["deviceMake"] = "Wii U"
        client["deviceModel"] = "Nintendo WiiU"
        client["userAgent"] = userAgent
        context["client"] = client
    }
}
