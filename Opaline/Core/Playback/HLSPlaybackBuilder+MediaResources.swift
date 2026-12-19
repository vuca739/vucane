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
        let videoPl = HLSGenerator.mediaPlaylist(
            resourceURI: videoURI,
            initBytes: vidFmt.initRangeEnd + 1,
            dataStartOffset: Int64(vidFmt.indexRangeEnd + 1),
            segments: videoSegments,
            startAt: input.startAt
        )
        let audioPl = HLSGenerator.mediaPlaylist(
            resourceURI: audioURI,
            initBytes: audFmt.initRangeEnd + 1,
            dataStartOffset: Int64(audFmt.indexRangeEnd + 1),
            segments: audioSegments,
            startAt: input.startAt
        )
        loader.register(path: "video.m3u8", content: videoPl)
        loader.register(path: "audio.m3u8", content: audioPl)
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
