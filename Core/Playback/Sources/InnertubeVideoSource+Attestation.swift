import Foundation

// MARK: - Proving the client to the stream server

extension InnertubeVideoSource {
    /// A television has to prove itself before the stream server will serve
    /// it; the anonymous clients are taken as they are. GVS PO Tokens are
    /// minted for the requested video, then attached to every SABR request.
    func mintingTokenIfNeeded(
        videoId: String,
        completion: @escaping (String?) -> Void
    ) {
        guard let binding = client.poTokenBinding(videoId: videoId) else {
            sabrPoToken = nil
            sabrPoTokenValue = nil
            completion(nil)
            return
        }
        poTokenProvider.fetchSessionToken(
            identifier: binding, client: client.name
        ) { [weak self] result in
            guard let token = try? result.get() else {
                AppLog.player("tv: no pot minted, playback will likely be refused")
                self?.sabrPoToken = nil
                self?.sabrPoTokenValue = nil
                completion(nil)
                return
            }
            self?.sabrPoToken = SABRDelivery.decodeConfig(token)
            self?.sabrPoTokenValue = token
            completion(token)
        }
    }
}
