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
        // HLS media segments are special: AVFoundation may reject bytes
        // supplied through respond(with:) with CoreMedia -12881. For media
        // resources, hand the actual HTTPS URL back to AVFoundation instead.
        // Keep playlists on the custom scheme; only registered media tracks
        // reach this method.
        var redirectRequest = URLRequest(url: source.url)
        redirectRequest.httpMethod = "GET"
        redirectRequest.timeoutInterval = 25
        source.headers.forEach {
            redirectRequest.setValue($1, forHTTPHeaderField: $0)
        }

        if let dataRequest = request.dataRequest {
            guard let range = requestedRange(for: dataRequest, source: source) else {
                request.finishLoading(with: rangeError(
                    code: -1,
                    message: "Invalid media byte range"
                ))
                return true
            }
            redirectRequest.setValue(
                "bytes=\\(range.offset)-\\(range.end)",
                forHTTPHeaderField: HTTPHeader.range
            )
            AppLog.hls(
                "range redirect offset=\\(range.offset) length=\\(range.length) "
                    + "to=\\(source.url.host ?? "media")"
            )
        } else {
            AppLog.hls("media metadata redirect to=\\(source.url.host ?? "media")")
        }

        // Apple's HLS resource-loader contract accepts redirects for media
        // segments. It does not accept app-supplied segment bytes. Supply the
        // 302 response together with the destination request, then let
        // AVFoundation perform the HTTPS request and manage its buffering.
        request.redirect = redirectRequest
        request.response = HTTPURLResponse(
            url: source.url,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": source.url.absoluteString]
        )
        request.finishLoading()
        return true
    }

    func cancelRangeRequest(_ request: AVAssetResourceLoadingRequest) {
        let identifier = ObjectIdentifier(request)
        guard activeRangeRequests.remove(identifier) != nil else {
            return
        }
        rangeTasks.removeValue(forKey: identifier)?.cancel()
        AppLog.hls("range cancelled id=\(identifier)")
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
        guard length > 0, offset <= Int64.max - length + 1 else {
            return nil
        }
        return ByteRange(
            offset: offset,
            end: offset + length - 1,
            length: length
        )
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
            let error = context.error ?? rangeError(
                code: -2,
                message: "Media range request returned no HTTP response"
            )
            AppLog.hls(
                "range failed offset=\(context.range.offset) "
                    + "length=\(context.range.length): \(error.localizedDescription)"
            )
            request.finishLoading(with: error)
            return
        }
        guard !UMPReader.isSABRErrorResponse(data) else {
            failSABRError(request)
            return
        }
        guard let bytes = acceptedRangeBytes(
            data,
            response: http,
            range: context.range,
            source: context.source
        ) else {
            failHTTPRange(
                request,
                statusCode: http.statusCode,
                range: context.range
            )
            return
        }
        fillMediaInformation(request, source: context.source)
        request.dataRequest?.respond(with: bytes)
        request.finishLoading()
        AppLog.hls(
            "range finished HTTP=\(http.statusCode) "
                + "offset=\(context.range.offset) bytes=\(bytes.count)"
        )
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
        range: ByteRange,
        source: RangeSource
    ) -> Data? {
        guard range.length <= Int64(Int.max) else {
            return nil
        }
        switch response.statusCode {
        case 206:
            guard let value = response.allHeaderFields.first(where: {
                ($0.key as? String)?.caseInsensitiveCompare("Content-Range")
                    == .orderedSame
            })?.value as? String,
                  let parsed = parseContentRange(value),
                  parsed.start == range.offset,
                  parsed.end == range.end,
                  parsed.total > parsed.end,
                  (source.contentLength <= 0 || parsed.total == source.contentLength),
                  Int64(data.count) == range.length else {
                return nil
            }
            return data
        case 200:
            // A server that ignores Range may only be used when it returned
            // the complete object and the requested slice starts at byte zero.
            // Never interpret the beginning of a full-object response as a
            // non-zero byte range.
            guard range.offset == 0,
                  range.length == source.contentLength,
                  Int64(data.count) == source.contentLength else {
                return nil
            }
            return data.prefix(Int(range.length))
        default:
            return nil
        }
    }

    private func parseContentRange(
        _ value: String
    ) -> (start: Int64, end: Int64, total: Int64)? {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let total = Int64(parts[1]),
              total > 0 else {
            return nil
        }
        let rangePart = parts[0].trimmingCharacters(in: .whitespaces)
        guard rangePart.lowercased().hasPrefix("bytes ") else {
            return nil
        }
        let numbers = rangePart.dropFirst(6).split(
            separator: "-", omittingEmptySubsequences: false
        )
        guard numbers.count == 2,
              let start = Int64(numbers[0]),
              let end = Int64(numbers[1]),
              start >= 0, end >= start, end < total else {
            return nil
        }
        return (start, end, total)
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
            message: "Media range response did not match requested byte range"
        ))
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
