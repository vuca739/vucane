import AVFoundation
import Foundation

// MARK: - Proxied media byte ranges

extension HLSPlaylistLoader {
    private struct ByteRange {
        let offset: Int64
        let end: Int64
        let length: Int64
    }

    private struct RangeResponseContext {
        let source: RangeSource
        let range: ByteRange
        let data: Data?
        let response: URLResponse?
        let error: Error?
    }

    func loadRangeRequest(
        _ request: AVAssetResourceLoadingRequest,
        source: RangeSource
    ) -> Bool {
        guard let dataRequest = request.dataRequest,
              let range = requestedRange(for: dataRequest, source: source) else {
            finishMetadataOnlyRequest(request, source: source)
            return true
        }
        var urlRequest = URLRequest(url: source.url)
        urlRequest.httpMethod = "GET"
        source.headers.forEach { urlRequest.setValue($1, forHTTPHeaderField: $0) }
        urlRequest.setValue(
            "bytes=\(range.offset)-\(range.end)",
            forHTTPHeaderField: HTTPHeader.range
        )
        let identifier = ObjectIdentifier(request)
        let completion = rangeCompletionHandler(
            identifier: identifier,
            request: request,
            source: source,
            range: range
        )
        let task = rangeSession.dataTask(
            with: urlRequest,
            completionHandler: completion
        )
        rangeTasks[identifier] = task
        task.resume()
        return true
    }

    private func rangeCompletionHandler(
        identifier: ObjectIdentifier,
        request: AVAssetResourceLoadingRequest,
        source: RangeSource,
        range: ByteRange
    ) -> (Data?, URLResponse?, Error?) -> Void {
        { [weak self, weak request] data, response, error in
            guard let self else {
                return
            }
            self.loaderQueue.async {
                self.rangeTasks.removeValue(forKey: identifier)
                guard let request else {
                    return
                }
                self.finishRangeRequest(
                    request,
                    context: RangeResponseContext(
                        source: source,
                        range: range,
                        data: data,
                        response: response,
                        error: error
                    )
                )
            }
        }
    }

    func cancelRangeRequest(_ request: AVAssetResourceLoadingRequest) {
        let identifier = ObjectIdentifier(request)
        rangeTasks.removeValue(forKey: identifier)?.cancel()
    }

    private func requestedRange(
        for request: AVAssetResourceLoadingDataRequest,
        source: RangeSource
    ) -> ByteRange? {
        let offset = max(request.currentOffset, request.requestedOffset)
        guard source.contentLength > 0,
              offset >= 0,
              offset < source.contentLength else {
            return nil
        }
        let remaining = source.contentLength - offset
        let desired = request.requestsAllDataToEndOfResource
            ? remaining
            : Int64(request.requestedLength)
        guard desired > 0 else {
            return nil
        }
        let length = min(desired, remaining)
        return ByteRange(offset: offset, end: offset + length - 1, length: length)
    }

    private func finishMetadataOnlyRequest(
        _ request: AVAssetResourceLoadingRequest,
        source: RangeSource
    ) {
        guard request.dataRequest == nil else {
            request.finishLoading(with: rangeError(
                code: -1,
                message: "Invalid media byte range"
            ))
            return
        }
        fillMediaInformation(request, source: source)
        request.finishLoading()
    }

    private func finishRangeRequest(
        _ request: AVAssetResourceLoadingRequest,
        context: RangeResponseContext
    ) {
        guard context.error == nil, let data = context.data,
              let http = context.response as? HTTPURLResponse else {
            request.finishLoading(with: context.error ?? rangeError(
                code: -2,
                message: "Media range request returned no response"
            ))
            return
        }
        guard !UMPReader.isSABRErrorResponse(data) else {
            failSABRError(request)
            return
        }
        guard let bytes = acceptedRangeBytes(
            data, response: http, range: context.range
        ) else {
            failHTTPRange(request, statusCode: http.statusCode, range: context.range)
            return
        }
        fillMediaInformation(request, source: context.source)
        request.dataRequest?.respond(with: bytes)
        request.finishLoading()
    }

    private func failSABRError(_ request: AVAssetResourceLoadingRequest) {
        AppLog.hls("Morphe fallback: plain media URL returned UMP SABR error")
        request.finishLoading(with: rangeError(
            code: 44,
            message: "UMP SABR error response"
        ))
    }

    private func acceptedRangeBytes(
        _ data: Data,
        response: HTTPURLResponse,
        range: ByteRange
    ) -> Data? {
        guard response.statusCode == 206 || response.statusCode == 200,
              let bytes = requestedBytes(
                  data,
                  statusCode: response.statusCode,
                  range: range
              ), !bytes.isEmpty else {
            return nil
        }
        return bytes
    }

    private func failHTTPRange(
        _ request: AVAssetResourceLoadingRequest,
        statusCode: Int,
        range: ByteRange
    ) {
        AppLog.hls(
            "media range failed: HTTP \(statusCode) "
                + "offset=\(range.offset) length=\(range.length)"
        )
        request.finishLoading(with: rangeError(
            code: statusCode,
            message: "Media range request failed"
        ))
    }

    private func requestedBytes(
        _ data: Data,
        statusCode: Int,
        range: ByteRange
    ) -> Data? {
        let length = Int(range.length)
        if statusCode == 206 {
            return data.count > length ? data.prefix(length) : data
        }
        if range.offset == 0 {
            return data.count > length ? data.prefix(length) : data
        }
        let start = Int(range.offset)
        let end = Int(range.end + 1)
        guard data.count >= end else {
            return nil
        }
        return data.subdata(in: start..<end)
    }

    private func fillMediaInformation(
        _ request: AVAssetResourceLoadingRequest,
        source: RangeSource
    ) {
        guard let info = request.contentInformationRequest else {
            return
        }
        info.contentType = "public.mpeg-4"
        info.contentLength = source.contentLength
        info.isByteRangeAccessSupported = true
    }

    private func rangeError(code: Int, message: String) -> NSError {
        NSError(
            domain: "HLSPlaylistLoader",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
