import Foundation

/// The server's pacing, from `NextRequestPolicy`.
struct SABRPolicy {
    /// Field 4: hold off this long before the next request.
    var backoffMs = 0
    /// Field 7: carried by every later request.
    var playbackCookie: Data?
}

/// Reads one response and keeps the one segment it was asked for.
///
/// The first media header for the requested format claims the response: its
/// `MEDIA` parts are collected and everything else the server sends — the
/// other track, the segments after this one — is dropped on the floor. That is
/// how googlevideo's player adapter does it, and it is what makes a request
/// mean one segment rather than "some of the stream, from around here".
final class SABRSegmentCollector {
    let request: SABRSegmentRequest
    private let expectedVideoId: String?
    private let reader = UMPReader()
    private var headers: [Int: MediaHeader] = [:]
    private var wantedHeaderId: Int?
    private var chunks: [Data] = []
    private(set) var received = 0
    private(set) var isDone = false
    private(set) var failure: Error?
    private(set) var policy: SABRPolicy?
    private(set) var streamProtectionStatus: Int?
    /// Server-provided retry budget for pending stream attestation.
    private(set) var streamProtectionMaxRetries = 1
    /// Server's no-data timeout for subsequent segment requests, in ms.
    private(set) var noDataTimeoutMs: Int?
    private(set) var redirectURL: URL?
    /// Token supplied by UMP part 46 for the next /player request.
    private(set) var reloadPlaybackToken: String?
    /// Source identifier from UMP part 45 (field 3).
    private(set) var seekSource: Int?
    /// What was collected, for the next request to acknowledge.
    private(set) var deliveredRange: SABRBufferedRange?
    /// Every part type the response carried, in order — the only way to see
    /// what the server answered with when it answers without media.
    private(set) var seenTypes: [Int] = []
    private(set) var contextParts: [SABRContextPart] = []

    var label: String {
        let kind = request.isInit ? "init" : "\(request.sequence)"
        return "\(request.format.itag)/\(kind)@\(request.timeMs)ms"
    }

    /// The collected bytes, sliced to the init range when one was asked for.
    ///
    /// Not gated on `MEDIA_END`: that part is how the end of a segment is
    /// normally known, but a response that simply stops after delivering one
    /// has still delivered it.
    var segment: Data? {
        guard !chunks.isEmpty else {
            return nil
        }
        var data = chunks.count == 1 ? chunks[0] : chunks.reduce(into: Data()) { $0 += $1 }
        if let length = request.initRange {
            data = data.prefix(length)
        }
        return data
    }

    /// What a response without media carried instead, for the log.
    var noMediaLine: String {
        "\(label): no media in \(received)B, parts \(seenTypes)"
    }

    init(request: SABRSegmentRequest, expectedVideoId: String? = nil) {
        self.request = request
        self.expectedVideoId = expectedVideoId
    }

    /// Whether a served header is the track that was asked for. A request
    /// without `xtags` takes whatever comes — single-audio videos name no
    /// track at all.
    private static func sameTrack(_ served: String?, _ wanted: String?) -> Bool {
        guard let wanted, !wanted.isEmpty else {
            return true
        }
        // If the request names a specific track, a missing response xtags
        // cannot prove that this is the requested track.
        guard let served, !served.isEmpty else {
            return false
        }
        return served == wanted
    }

    func append(_ chunk: Data) {
        received += chunk.count
        reader.append(
            chunk,
            onPart: { [weak self] part in
                guard let self, !self.isDone else { return }
                self.handle(part)
            },
            onMediaPart: { [weak self] in
                guard let self, !self.isDone else { return }
                self.seenTypes.append(UMPPartType.media.rawValue)
            },
            onMedia: { [weak self] id, bytes in
                guard let self, !self.isDone else { return }
                self.collect(id: id, bytes: bytes)
            }
        )
    }

    /// Marks a successful HTTP response as complete when the server omitted
    /// MEDIA_END. Call only after the transport has reached EOF successfully.
    func finishResponse() {
        guard !isDone, !chunks.isEmpty else { return }
        isDone = true
    }

    private func handle(_ part: UMPPart) {
        seenTypes.append(part.type)
        switch UMPPartType(rawValue: part.type) {
        case .mediaHeader:
            noteHeader(part.payload)
        case .mediaEnd:
            finishIfWanted(part.payload)
        case .nextRequestPolicy:
            notePolicy(Protobuf.parse(part.payload))
        case .sabrRedirect:
            noteRedirect(part.payload)
        case .sabrContextUpdate, .sabrContextSendingPolicy:
            contextParts.append(SABRContextPart(type: part.type, payload: part.payload))
        default:
            handleDirective(part)
        }
    }

    /// The parts that say something about the session rather than the media.
    private func handleDirective(_ part: UMPPart) {
        switch UMPPartType(rawValue: part.type) {
        case .requestCancellationPolicy:
            let timeout = Protobuf.parse(part.payload).number(3) ?? 0
            if timeout > 0 {
                noDataTimeoutMs = min(max(timeout, 1_000), 60_000)
            }
        case .streamProtectionStatus:
            // 1 = OK, 2 = attestation pending, 3 = attestation required.
            let fields = Protobuf.parse(part.payload)
            let status = fields.number(1) ?? 0
            streamProtectionStatus = status
            streamProtectionMaxRetries = min(max(fields.number(2) ?? 1, 0), 5)
            if status >= 2 {
                AppLog.hls(
                    "sabr stream protection status: \(status), " +
                    "max retries: \(streamProtectionMaxRetries)"
                )
            }
        case .sabrError:
            handleSABRError(part.payload)
        case .sabrSeek:
            noteSeek(part.payload)
        case .reloadPlayerResponse:
            noteReloadPlayerResponse(part.payload)
        default:
            break
        }
    }

    /// Morphe confirms SabrSeek field 3 is seekSource. Sources 10 and 11
    /// describe the server's playback/segment start, not a new timestamp.
    /// This is metadata: do not stop collecting or issue another segment request.
    private func noteSeek(_ payload: Data) {
        let source = Protobuf.parse(payload).number(3)
        seekSource = source
        if let source, source == 10 || source == 11 {
            AppLog.hls("sabr ignored server playback-start seek (source \(source))")
        }
    }

    /// ReloadPlayerResponse(1) -> ReloadPlaybackParams(1) -> token.
    /// Some older responses wrap the params in an extra context message, so
    /// accept that legacy shape as a fallback without treating arbitrary
    /// protobuf bytes as a token.
    /// A reload directive always requests a fresh player response. The token
    /// is optional: unreadable payloads fall back to a token-less refresh.
    private func noteReloadPlayerResponse(_ payload: Data) {
        let token = Self.findReloadToken(in: payload, depth: 0)
        if token == nil {
            let head = payload.prefix(64).map { String(format: "%02x", $0) }.joined()
            AppLog.hls(
                "sabr reload-player-response without a readable token " +
                "(\(payload.count)B, head \(head)); refreshing without it"
            )
        } else {
            AppLog.hls("sabr requested player response reload")
        }
        reloadPlaybackToken = token ?? ""
        isDone = true
    }

    /// Walk nested protobuf messages instead of relying on one exact wrapper.
    private static func findReloadToken(in payload: Data, depth: Int) -> String? {
        guard depth < 4 else { return nil }
        let fields = Protobuf.parse(payload)
        for field in fields.keys.sorted() {
            for value in fields[field] ?? [] {
                guard case .data(let bytes) = value, !bytes.isEmpty else { continue }
                if let text = String(data: bytes, encoding: .utf8),
                   isValidReloadPlaybackToken(text) {
                    return text
                }
                if let nested = findReloadToken(in: bytes, depth: depth + 1) {
                    return nested
                }
            }
        }
        return nil
    }

    private static func isValidReloadPlaybackToken(_ token: String) -> Bool {
        !token.isEmpty
            && token.utf8.count <= 16_384
            && token.rangeOfCharacter(from: .controlCharacters) == nil
            && token.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    private func handleSABRError(_ payload: Data) {
        let fields = Protobuf.parse(payload)
        let type = fields.string(1) ?? "unknown"
        let codeLabel = fields.number(2).map(String.init) ?? "unknown"
        AppLog.hls("sabr error: type=\(type), code=\(codeLabel)")
        failure = SABRError.server("server rejected the request (\(type), code \(codeLabel))")
        isDone = true
    }

    /// Records a header, and claims the response for the first one that is the
    /// format this request is about.
    private func noteHeader(_ payload: Data) {
        let fields = Protobuf.parse(payload)
        guard let header = MediaHeader(payload) else {
            return
        }
        if let expectedVideoId, let servedVideoId = header.videoId,
           !servedVideoId.isEmpty, servedVideoId != expectedVideoId {
            failure = SABRError.server("media belongs to another video")
            isDone = true
            AppLog.hls("sabr rejected media for another video: expected \(expectedVideoId), got \(servedVideoId)")
            return
        }
        let id = fields.number(1) ?? 0
        headers[id] = header
        // The itag alone does not name a track: every dub of a video carries
        // the same one, and only `xtags` tells them apart. A response can hold
        // several of them, so claiming the first matching itag is how a
        // request for a dub ends up playing the original.
        guard wantedHeaderId == nil, header.itag == request.format.itag,
              header.isInit == request.isInit,
              Self.sameTrack(header.xtags, request.format.xtags) else {
            return
        }
        wantedHeaderId = id
        AppLog.hls(
            "sabr \(label) served itag \(header.itag) xtags \(header.xtags ?? "-")"
        )
        // An init segment is not a position in the stream, so it must not be
        // acknowledged as one: a buffered range starting at 0 alongside a
        // player time in the middle of the video is a contradiction, and the
        // server answers it with start policies and no media. googlevideo's
        // own adapter builds ranges from media headers only, never init ones.
        guard !request.isInit else {
            return
        }
        deliveredRange = SABRBufferedRange(
            format: request.format,
            startMs: header.startMs,
            durationMs: header.durationMs,
            startSequence: header.sequence,
            endSequence: header.sequence,
            timescale: header.timescale
        )
    }

    /// The reader has consumed the media-header id; retain only the media
    /// bytes, directly from the network chunk.
    private func collect(id: UInt64, bytes: Data) {
        guard let wantedHeaderId, wantedHeaderId >= 0,
              id == UInt64(wantedHeaderId), !bytes.isEmpty else {
            return
        }
        chunks.append(bytes)
    }

    private func finishIfWanted(_ payload: Data) {
        guard let (id, _) = Protobuf.readVarint(payload, 0),
              let wantedHeaderId, wantedHeaderId >= 0,
              id == UInt64(wantedHeaderId) else {
            return
        }
        isDone = true
    }

    private func noteRedirect(_ payload: Data) {
        guard let value = Protobuf.parse(payload).string(1),
              value.utf8.count <= 4_096,
              let candidate = URL(string: value),
              candidate.scheme?.lowercased() == "https",
              let host = candidate.host?.lowercased(),
              host == "googlevideo.com" || host.hasSuffix(".googlevideo.com"),
              candidate.port == nil || candidate.port == 443,
              candidate.user == nil, candidate.password == nil else {
            return
        }
        redirectURL = candidate
        isDone = true
    }

    private func notePolicy(_ fields: [Int: [Protobuf.Value]]) {
        policy = SABRPolicy(backoffMs: fields.number(4) ?? 0, playbackCookie: fields.data(7))
    }
}
