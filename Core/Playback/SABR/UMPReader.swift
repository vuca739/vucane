import Foundation

/// One UMP part whose payload is small enough to inspect as a message.
struct UMPPart {
    let type: Int
    let payload: Data
}

/// Part types understood by the SABR adapter.
enum UMPPartType: Int {
    case mediaHeader = 20
    case media = 21
    case mediaEnd = 22
    case nextRequestPolicy = 35
    case formatInitializationMetadata = 42
    case sabrRedirect = 43
    case sabrError = 44
    case sabrSeek = 45
    case reloadPlayerResponse = 46
    case playbackStartPolicy = 47
    case requestIdentifier = 52
    case requestCancellationPolicy = 53
    case sabrContextUpdate = 57
    case streamProtectionStatus = 58
    case sabrContextSendingPolicy = 59
    case endOfTrack = 62
}

/// Incremental UMP reader. MEDIA payloads are delivered in slices as they
/// arrive; only control parts are accumulated for inspection.
final class UMPReader {
    private static let maxControlPartSize = 1_048_576

    private var integerBuffer = Data()
    private var currentPartType: Int?
    private var partRemaining: Int?
    private var partPayload = Data()
    private var discardPartPayload = false
    private var mediaIDBuffer = Data()
    private var mediaID: UInt64?
    private var invalidMediaID = false

    /// UMP varint: the first byte encodes the byte count and value's high bits;
    /// following bytes are little-endian.
    static func readVarint(_ data: Data, _ offset: Int) -> (Int, Int)? {
        guard offset >= 0, offset < data.count else { return nil }
        let first = Int(data[data.startIndex + offset])
        let length: Int
        switch first {
        case ..<128: length = 1
        case ..<192: length = 2
        case ..<224: length = 3
        case ..<240: length = 4
        default: length = 5
        }
        guard offset <= data.count, length <= data.count - offset else { return nil }
        if length == 5 {
            return (Int(readLittleEndian(data, offset + 1, count: 4)), offset + 5)
        }
        let head = first & (0xFF >> length)
        let tail = readLittleEndian(data, offset + 1, count: length - 1)
        return (head + (Int(tail) << (8 - length)), offset + length)
    }

    static func isSABRErrorResponse(_ data: Data) -> Bool {
        guard let (type, afterType) = readVarint(data, 0),
              type == UMPPartType.sabrError.rawValue,
              let (size, afterSize) = readVarint(data, afterType),
              size >= 0, afterSize <= data.count,
              size <= data.count - afterSize else { return false }
        return true
    }

    private static func readLittleEndian(_ data: Data, _ offset: Int, count: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<count {
            value |= UInt64(data[data.startIndex + offset + index]) << (8 * index)
        }
        return value
    }

    /// Reads an integer even when its bytes straddle HTTP chunks.
    private func readInteger(from chunk: Data, offset: inout Int) -> Int? {
        while offset < chunk.count {
            integerBuffer.append(chunk[chunk.startIndex + offset])
            offset += 1
            if let (value, end) = Self.readVarint(integerBuffer, 0),
               end == integerBuffer.count {
                integerBuffer.removeAll(keepingCapacity: true)
                return value
            }
            if integerBuffer.count >= 5 {
                integerBuffer.removeAll(keepingCapacity: false)
                return nil
            }
        }
        return nil
    }

    /// Consumes a network chunk. Control parts are emitted when complete;
    /// MEDIA parts are streamed after their leading header id is decoded.
    func append(
        _ chunk: Data,
        onPart: (UMPPart) -> Void,
        onMediaPart: () -> Void,
        onMedia: (UInt64, Data) -> Void
    ) {
        var offset = 0
        while offset < chunk.count || partRemaining == 0 {
            if currentPartType == nil {
                guard let type = readInteger(from: chunk, offset: &offset) else { return }
                currentPartType = type
            }
            if partRemaining == nil {
                guard let size = readInteger(from: chunk, offset: &offset), size >= 0 else { return }
                partRemaining = size
                partPayload.removeAll(keepingCapacity: true)
                mediaIDBuffer.removeAll(keepingCapacity: true)
                mediaID = nil
                invalidMediaID = false
                discardPartPayload = currentPartType != UMPPartType.media.rawValue
                    && size > Self.maxControlPartSize
                if currentPartType == UMPPartType.media.rawValue {
                    onMediaPart()
                }
            }

            guard let remaining = partRemaining else { return }
            let count = min(remaining, chunk.count - offset)
            let end = offset + count
            if currentPartType == UMPPartType.media.rawValue {
                consumeMedia(chunk, from: offset, to: end, onMedia: onMedia)
            } else if !discardPartPayload, count > 0 {
                partPayload.append(contentsOf: chunk[(chunk.startIndex + offset)..<(chunk.startIndex + end)])
            }
            offset = end
            partRemaining = remaining - count

            if partRemaining == 0 {
                if currentPartType != UMPPartType.media.rawValue && !discardPartPayload {
                    onPart(UMPPart(type: currentPartType ?? 0, payload: partPayload))
                }
                currentPartType = nil
                partRemaining = nil
                partPayload.removeAll(keepingCapacity: true)
                mediaIDBuffer.removeAll(keepingCapacity: true)
                mediaID = nil
                invalidMediaID = false
            } else if count == 0 {
                return
            }
        }
    }

    private func consumeMedia(
        _ chunk: Data,
        from start: Int,
        to end: Int,
        onMedia: (UInt64, Data) -> Void
    ) {
        var offset = start
        while offset < end, mediaID == nil, !invalidMediaID {
            mediaIDBuffer.append(chunk[chunk.startIndex + offset])
            offset += 1
            if let (id, consumed) = Protobuf.readVarint(mediaIDBuffer, 0),
               consumed == mediaIDBuffer.count {
                mediaID = id
            } else if mediaIDBuffer.count >= 10 {
                invalidMediaID = true
            }
        }
        if let mediaID, offset < end {
            onMedia(mediaID, chunk[(chunk.startIndex + offset)..<(chunk.startIndex + end)])
        }
    }
}
