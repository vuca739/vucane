import Foundation

// MARK: - sidx parsing

extension HLSGenerator {
    /// Parse a sidx box from raw data.
    static func parseSidx(data: Data) -> [SidxSegment]? {
        var pos = 0
        while pos + 8 <= data.count {
            guard let size = data.readBigUInt32(at: pos) else {
                return nil
            }
            var boxSize = Int64(size)
            let boxType = data.readFourCC(at: pos + 4)
            if boxSize == 1, pos + 16 <= data.count {
                guard let extendedSize = data.readBigUInt64(at: pos + 8) else {
                    return nil
                }
                boxSize = Int64(bitPattern: extendedSize)
            }
            guard boxSize >= 8,
                  boxSize <= Int64(data.count - pos) else {
                break
            }
            if boxType == "sidx" {
                let clamped = Int(
                    min(boxSize, Int64(data.count - pos))
                )
                return parseSidxContent(
                    data: data,
                    boxStart: pos,
                    boxSize: clamped
                )
            }
            pos += Int(boxSize)
        }
        return nil
    }

    private static func parseSidxHeader(
        data: Data,
        boxStart: Int,
        boxEnd: Int
    ) -> SidxHeader? {
        var pos = boxStart + 8
        guard pos + 4 <= boxEnd,
              let version = data.byte(at: pos) else {
            return nil
        }
        pos += 4
        guard pos + 8 <= boxEnd,
              let timescale = data.readBigUInt32(at: pos + 4),
              timescale > 0 else {
            return nil
        }
        pos += 8
        let timeFieldSize = version == 0 ? 8 : 16
        guard pos + timeFieldSize <= boxEnd else {
            return nil
        }
        pos += timeFieldSize
        guard pos + 4 <= boxEnd else {
            return nil
        }
        pos += 2
        let refCount = Int(readBigUInt16(data: data, at: pos))
        pos += 2
        return SidxHeader(
            timescale: timescale,
            referenceCount: refCount,
            referencesStart: pos
        )
    }

    private static func parseSidxContent(
        data: Data,
        boxStart: Int,
        boxSize: Int
    ) -> [SidxSegment]? {
        let boxEnd = boxStart + boxSize
        guard let header = parseSidxHeader(
            data: data,
            boxStart: boxStart,
            boxEnd: boxEnd
        ) else {
            return nil
        }
        return parseSidxSegments(
            data: data,
            header: header,
            boxEnd: boxEnd
        )
    }

    private static func parseSidxSegments(
        data: Data,
        header: SidxHeader,
        boxEnd: Int
    ) -> [SidxSegment]? {
        guard header.referenceCount <= (boxEnd - header.referencesStart) / 12 else {
            return nil
        }
        var segments: [SidxSegment] = []
        segments.reserveCapacity(header.referenceCount)
        var currentOffset: Int64 = 0
        var pos = header.referencesStart
        for _ in 0..<header.referenceCount {
            guard let refWord = data.readBigUInt32(at: pos),
                  let subDur = data.readBigUInt32(at: pos + 4) else {
                return nil
            }
            let refSize = Int64(refWord & 0x7FFF_FFFF)
            let duration = Double(subDur) / Double(header.timescale)
            segments.append(SidxSegment(
                offset: currentOffset,
                size: refSize,
                duration: duration
            ))
            currentOffset += refSize
            pos += 12
        }
        return segments.isEmpty ? nil : segments
    }
}
