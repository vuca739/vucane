import Foundation

// MARK: - Ranged fetches and visitor identity health

extension HLSPlaybackBuilder {
    /// Bytes a throttled visitor identity is allowed before googlevideo cuts
    /// it off — about 65 s of media, ~1 MiB of audio. Asking for more than
    /// this in one range is refused outright, which is what the probe leans on.
    private static let throttleWindowBytes: Int64 = 1_050_000

    /// A HEAD asking for a range twice the throttle window. A flagged identity
    /// refuses it with 403; a clean one answers 206. HEAD carries no body, so
    /// the probe costs nothing and does not spend the window either way.
    ///
    /// The offset does not matter — the limit counts bytes served, not how far
    /// into the file they are, which is why probing a single byte high up in
    /// the file said "healthy" for identities that then died ten seconds in.
    static func probeIdentity(
        input: BuildInput,
        completion: @escaping (Bool) -> Void
    ) {
        let start = Int64(input.audioFormat.indexRangeEnd) + 1
        let end = start + throttleWindowBytes * 2
        // A file shorter than the window can never hit it — nothing to probe.
        guard end < input.audioFormat.contentLength else {
            completion(true)
            return
        }
        let probe = RangeRequest(
            url: input.audioURL,
            start: start,
            end: end,
            headers: input.headers
        )
        headStatus(of: probe) { code in
            // Only an outright 403 means "this identity is throttled". A
            // transport error reports 0 — unknown, not guilty: burning an
            // identity over flaky wifi would churn for nothing.
            let healthy = code != 403
            AppLog.hls(
                "identity probe: \(healthy ? "ok" : "throttled")"
                    + " (HTTP \(code))"
            )
            if !healthy {
                InnertubeSession.invalidateVisitorIdentity(
                    reason: "googlevideo throttle"
                )
            }
            completion(healthy)
        }
    }

    /// Status code of a HEAD for the given range. Reports 0 when the request
    /// could not be made at all, which the caller reads as "cannot tell".
    private static func headStatus(
        of request: RangeRequest,
        completion: @escaping (Int) -> Void
    ) {
        var urlReq = URLRequest(url: request.url)
        urlReq.httpMethod = "HEAD"
        for (key, value) in request.headers {
            urlReq.setValue(value, forHTTPHeaderField: key)
        }
        urlReq.setValue(
            "bytes=\(request.start)-\(request.end)",
            forHTTPHeaderField: HTTPHeader.range
        )
        let task = URLSession.shared.dataTask(
            with: urlReq
        ) { _, response, error in
            if let error {
                AppLog.hls(
                    "identity probe failed: \(error.localizedDescription)"
                )
            }
            completion((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        task.resume()
    }

    /// Fetch a byte range from a URL with custom headers.
    static func fetchRangeData(
        request: RangeRequest,
        completion: @escaping (Data?) -> Void
    ) {
        var urlReq = URLRequest(url: request.url)
        urlReq.timeoutInterval = 25
        for (headerKey, headerVal) in request.headers {
            urlReq.setValue(headerVal, forHTTPHeaderField: headerKey)
        }
        let rv = "bytes=\(request.start)-\(request.end)"
        urlReq.setValue(rv, forHTTPHeaderField: HTTPHeader.range)
        let task = URLSession.shared.dataTask(with: urlReq) { data, response, error in
            if let error {
                AppLog.hls("range fetch failed: \(error.localizedDescription)")
                completion(nil)
                return
            }
            let http = response as? HTTPURLResponse
            let code = http?.statusCode ?? 0
            guard let data, let http else {
                completion(nil)
                return
            }
            guard Self.acceptedIndexRange(
                data, response: http, request: request
            ) else {
                logRangeFailure(
                    code: code, request: request, http: http, data: data
                )
                completion(nil)
                return
            }

            // Morphe detects UMP part 44 before the native player sees a
            // successful HTTP response. YouTube can return the SABR error
            // envelope with HTTP 200; treating those bytes as an MP4 SIDX
            // produces a misleading parse failure instead of a source failure.
            if UMPReader.isSABRErrorResponse(data) {
                AppLog.hls(
                    "range fetch received UMP SABR error (HTTP \(code)); "
                        + "rejecting this plain-stream source"
                )
                completion(nil)
                return
            }
            completion(data)
        }
        task.resume()
    }

    /// The SIDX parser assumes the fetched bytes begin exactly at the
    /// requested index-range offset. Validate that assumption before parsing.
    private static func acceptedIndexRange(
        _ data: Data,
        response: HTTPURLResponse,
        request: RangeRequest
    ) -> Bool {
        let expectedLength = request.end - request.start + 1
        guard expectedLength > 0,
              expectedLength <= Int64(Int.max) else {
            return false
        }
        if response.statusCode == 206 {
            guard let value = response.allHeaderFields.first(where: {
                ($0.key as? String)?.caseInsensitiveCompare("Content-Range")
                    == .orderedSame
            })?.value as? String else {
                return false
            }
            let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let total = Int64(parts[1]),
                  total > request.end else {
                return false
            }
            let rangePart = parts[0].trimmingCharacters(in: .whitespaces)
            guard rangePart.lowercased().hasPrefix("bytes ") else {
                return false
            }
            let values = rangePart.dropFirst(6).split(
                separator: "-", omittingEmptySubsequences: false
            )
            guard values.count == 2,
                  let start = Int64(values[0]),
                  let end = Int64(values[1]) else {
                return false
            }
            return start == request.start
                && end == request.end
                && Int64(data.count) == expectedLength
        }
        // A 200 response is only valid if the request covered the entire
        // object from byte zero. Never parse a full-object body as an offset
        // index range.
        return response.statusCode == 200
            && request.start == 0
            && Int64(data.count) == expectedLength
    }
}
