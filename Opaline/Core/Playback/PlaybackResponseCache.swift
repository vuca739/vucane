import Foundation

/// Short-lived Player Response cache scoped to one video, client and visitor
/// identity generation. It is intentionally invalidated before recovery so an
/// expired signed URL can never be replayed from cache.
final class PlaybackResponseCache {
    private struct Key: Hashable {
        let videoId: String
        let clientName: String
        let poToken: String
        let identityGeneration: Int
    }

    private struct Entry {
        let info: DirectPlaybackInfo
        let expiresAt: Date
    }

    private static let shared = PlaybackResponseCache()
    private static let lifetime: TimeInterval = 15
    private static let maxEntries = 40

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]

    private init() {}

    static func key(
        videoId: String,
        client: PlaybackClient,
        poToken: Data?
    ) -> AnyHashable {
        AnyHashable(Key(
            videoId: videoId,
            clientName: client.name,
            poToken: poToken?.base64EncodedString() ?? "",
            identityGeneration: InnertubeSession.identityGeneration
        ))
    }

    static func value(for key: AnyHashable) -> DirectPlaybackInfo? {
        shared.lock.lock()
        defer { shared.lock.unlock() }
        guard let typedKey = key.base as? Key,
              let entry = shared.entries[typedKey] else {
            return nil
        }
        guard entry.expiresAt > Date() else {
            shared.entries[typedKey] = nil
            return nil
        }
        return entry.info
    }

    static func store(_ info: DirectPlaybackInfo, for key: AnyHashable) {
        guard let typedKey = key.base as? Key else {
            return
        }
        shared.lock.lock()
        defer { shared.lock.unlock() }
        let now = Date()
        shared.entries = shared.entries.filter { $0.value.expiresAt > now }
        if shared.entries.count >= maxEntries,
           let oldest = shared.entries.min(by: {
               $0.value.expiresAt < $1.value.expiresAt
           })?.key {
            shared.entries[oldest] = nil
        }
        shared.entries[typedKey] = Entry(
            info: info,
            expiresAt: now.addingTimeInterval(lifetime)
        )
    }

    static func invalidate(videoId: String) {
        shared.lock.lock()
        shared.entries = shared.entries.filter { $0.key.videoId != videoId }
        shared.lock.unlock()
    }

    static func clear() {
        shared.lock.lock()
        shared.entries.removeAll()
        shared.lock.unlock()
    }
}
