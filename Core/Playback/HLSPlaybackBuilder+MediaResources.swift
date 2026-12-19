import Foundation

// MARK: - Media resource registration

extension HLSPlaybackBuilder {
    private enum MediaTrack {
        case video
        case audio

        var path: String {
            switch self {
            case .video:
                return "video"
            case .audio:
                return "audio"
            }
        }

        func url(in input: BuildInput) -> URL {
            switch self {
            case .video:
                return input.videoURL
            case .audio:
                return input.audioURL
            }
        }

        func format(in input: BuildInput) -> DashFormatInfo {
            switch self {
            case .video:
                return input.videoFormat
            case .audio:
                return input.audioFormat
            }
        }
    }

    static func registerMediaPlaylists(
        on loader: HLSPlaylistLoader,
        input: BuildInput,
        videoSegments: [SidxSegment],
        audioSegments: [SidxSegment]
    ) {
        let vidFmt = input.videoFormat
        let audFmt = input.audioFormat
        let videoURI = registerRangeSource(
            track: .video, input: input, loader: loader
        )
        let audioURI = registerRangeSource(
            track: .audio, input: input, loader: loader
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
        track: MediaTrack,
        input: BuildInput,
        loader: HLSPlaylistLoader
    ) -> String {
        let path = track.path
        let format = track.format(in: input)
        loader.registerRangeSource(
            path: path,
            url: track.url(in: input),
            headers: input.headers,
            contentLength: format.contentLength
        )
        return "\(HLSGenerator.scheme)://\(path)"
    }
}
