import AVFoundation
import Foundation

// MARK: - AVAssetResourceLoaderDelegate

final class HLSPlaylistLoader: NSObject,
    AVAssetResourceLoaderDelegate {
    struct RangeSource {
        let url: URL
        let headers: [String: String]
        let contentLength: Int64
    }

    let loaderQueue = DispatchQueue(
        label: "com.ytvlite.hls-loader"
    )

    // All mutable loader state is confined to loaderQueue. AVFoundation
    // invokes both resource-loader delegate methods on that same queue.
    var rangeSources: [String: RangeSource] = [:]
    var rangeTasks: [ObjectIdentifier: URLSessionDataTask] = [:]
    var activeRangeRequests = Set<ObjectIdentifier>()
    lazy var rangeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 40
        return URLSession(configuration: configuration)
    }()

    private var playlists: [String: Data] = [:]

    /// Register playlist content for a given path.
    func register(path: String, content: String) {
        playlists[path] = Data(content.utf8)
    }

    /// Register a media URL behind a custom HLS resource-loader URI.
    func registerRangeSource(
        path: String,
        url: URL,
        headers: [String: String],
        contentLength: Int64
    ) {
        rangeSources[path] = RangeSource(
            url: url,
            headers: headers,
            contentLength: contentLength
        )
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource
        request: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let url = request.request.url else {
            request.finishLoading(with: loaderError(
                code: -1, message: "HLS request has no URL"
            ))
            return true
        }
        AppLog.hls("request: \(url.absoluteString)")
        guard url.scheme == HLSGenerator.scheme else {
            let sch = url.scheme ?? "nil"
            AppLog.hls("non-custom scheme: \(sch)")
            request.finishLoading(with: loaderError(
                code: -2, message: "Unsupported HLS resource scheme: \(sch)"
            ))
            return true
        }
        if let host = url.host, let source = rangeSources[host] {
            return loadRangeRequest(request, source: source)
        }
        guard let key = resolvePlaylistKey(from: url),
              let data = playlists[key] else {
            logUnknownPath(url)
            request.finishLoading(with: loaderError(
                code: -3, message: "Unknown internal HLS playlist"
            ))
            return true
        }
        AppLog.hls("serving \(key) (\(data.count) bytes)")
        guard fillLoadingRequest(request, with: data) else {
            request.finishLoading(with: loaderError(
                code: -4, message: "Invalid internal HLS playlist range"
            ))
            return true
        }
        request.finishLoading()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        cancelRangeRequest(loadingRequest)
    }

    // MARK: - Private Helpers

    private func resolvePlaylistKey(
        from url: URL
    ) -> String? {
        if let host = url.host, playlists[host] != nil {
            return host
        }
        let trimmed = String(url.path.dropFirst())
        if playlists[trimmed] != nil {
            return trimmed
        }
        return nil
    }

    private func logUnknownPath(_ url: URL) {
        let host = url.host ?? "nil"
        let keys = Array(playlists.keys)
        AppLog.hls(
            "unknown: host=\(host)"
                + " path=\(url.path)"
                + " keys=\(keys)"
        )
    }

    private func fillLoadingRequest(
        _ request: AVAssetResourceLoadingRequest,
        with data: Data
    ) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = "public.m3u-playlist"
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = false
        }
        guard let dataReq = request.dataRequest else {
            return true
        }
        let requestedOffset = dataReq.requestedOffset
        guard requestedOffset >= 0,
              requestedOffset <= Int64(data.count) else {
            return false
        }
        let offset = Int(requestedOffset)
        let available = data.count - offset
        let length = dataReq.requestsAllDataToEndOfResource
            ? available
            : min(dataReq.requestedLength, available)
        guard length > 0 else {
            return false
        }
        dataReq.respond(with: data.subdata(in: offset..<(offset + length)))
        return true
    }

    private func loaderError(code: Int, message: String) -> NSError {
        NSError(
            domain: "HLSPlaylistLoader",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
