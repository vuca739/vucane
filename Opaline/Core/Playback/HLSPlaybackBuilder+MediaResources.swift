import Foundation

// MARK: - Media resource registration

extension HLSPlaybackBuilder {
    static func registerMediaPlaylists(
        on loader: HLSPlaylistLoader,
        input: BuildInput,
        videoSegments: [SidxSegment],
        audioSegments: [SidxSegment]
    ) {
        let vidFmt = input.videoFormat
        let audFmt = input.audioFormat
        let videoURI = registerRangeSource(
            path: "video",
            url: input.videoURL,
            format: vidFmt,
            input: input,
            loader: loader
        )
        let audioURI = registerRangeSource(
            path: "audio",
            url: input.audioURL,
            format: audFmt,
            input: input,
            loader: loader
        )
        let videoPl = mediaPlaylist(
            uri: videoURI,
            format: vidFmt,
            segments: videoSegments,
            startAt: input.startAt
        )
        let audioPl = mediaPlaylist(
            uri: audioURI,
            format: audFmt,
            segments: audioSegments,
            startAt: input.startAt
        )
        loader.register(path: "video.m3u8", content: videoPl)
        loader.register(path: "audio.m3u8", content: audioPl)
    }

    private static func mediaPlaylist(
        uri: String,
        format: DashFormatInfo,
        segments: [SidxSegment],
        startAt: Double?
    ) -> String {
        HLSGenerator.mediaPlaylist(
            resourceURI: uri,
            initBytes: format.initRangeEnd + 1,
            dataStartOffset: Int64(format.indexRangeEnd + 1),
            segments: segments,
            startAt: startAt
        )
    }

    private static func registerRangeSource(
        path: String,
        url: URL,
        format: DashFormatInfo,
        input: BuildInput,
        loader: HLSPlaylistLoader
    ) -> String {
        loader.registerRangeSource(
            path: path,
            url: url,
            headers: input.headers,
            contentLength: format.contentLength
        )
        return "\(HLSGenerator.scheme)://\(path)"
    }
}
