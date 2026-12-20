import Foundation

// MARK: - sidx parsing

extension HLSGenerator {
    /// Parse a sidx box from raw data. Segment offsets are relative to the
    /// byte immediately following the requested index range; the SIDX
    /// first_offset is therefore retained and applied to the first reference.
    static func parseSidx(data: Data) -> [SidxSegment]? {
        var pos = 0
        while pos + 8 <= data.count {
            guard let size = data.readBigUInt32(at: pos) else {
                return nil
            }
            var boxSize = Int64(size)
            let boxType = data.readFourCC(at: pos + 4)
            if boxSize == 1, pos + 16 <= data.count {
                guard let extendedSize = data.readBigUInt64(at: pos + 8),
                      extendedSize <= UInt64(Int64.max) else {
                    return nil
                }
                boxSize = Int64(extendedSize)
            } else if boxSize == 0 {
                boxSize = Int64(data.count - pos)
            }
            guard boxSize >= 8,
                  boxSize <= Int64(data.count - pos) else {
                return nil
            }
            if boxType == "sidx" {
                return parseSidxContent(
                    data: data,
                    boxStart: pos,
                    boxSize: Int(boxSize)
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
              let version = data.byte(at: pos),
              version == 0 || version == 1 else {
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
        guard pos + timeFieldSize + 4 <= boxEnd else {
            return nil
        }
        let firstOffset: Int64
        if version == 0 {
            guard let raw = data.readBigUInt32(at: pos + 4) else {
                return nil
            }
            firstOffset = Int64(raw)
        } else {
            guard let raw = data.readBigUInt64(at: pos + 8),
                  raw <= UInt64(Int64.max) else {
                return nil
            }
            firstOffset = Int64(raw)
        }
        pos += timeFieldSize
        pos += 2 // reserved
        let refCount = Int(readBigUInt16(data: data, at: pos))
        pos += 2
        return SidxHeader(
            timescale: timescale,
            referenceCount: refCount,
            firstOffset: firstOffset,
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
        // first_offset is measured from the end of the SIDX box, while the
        // generated playlist's base is the end of the complete HTTP index
        // range. Account for any trailing bytes after the box.
        let trailingBytes = Int64(data.count - boxEnd)
        guard header.firstOffset >= trailingBytes else {
            return nil
        }
        let adjustedHeader = SidxHeader(
            timescale: header.timescale,
            referenceCount: header.referenceCount,
            firstOffset: header.firstOffset - trailingBytes,
            referencesStart: header.referencesStart
        )
        return parseSidxSegments(
            data: data,
            header: adjustedHeader,
            boxEnd: boxEnd
        )
    }

    private static func parseSidxSegments(
        data: Data,
        header: SidxHeader,
        boxEnd: Int
    ) -> [SidxSegment]? {
        guard header.referenceCount > 0,
              header.referenceCount <= (boxEnd - header.referencesStart) / 12 else {
            return nil
        }
        var segments: [SidxSegment] = []
        segments.reserveCapacity(header.referenceCount)
        var currentOffset = header.firstOffset
        var pos = header.referencesStart
        for _ in 0..<header.referenceCount {
            guard let refWord = data.readBigUInt32(at: pos),
                  let subDur = data.readBigUInt32(at: pos + 4) else {
                return nil
            }
            // Hierarchical SIDX references require recursively parsing another
            // index. This loader only supports media references; reject rather
            // than silently treating an index reference as media bytes.
            guard refWord & 0x8000_0000 == 0 else {
                return nil
            }
            let refSize = Int64(refWord & 0x7FFF_FFFF)
            let duration = Double(subDur) / Double(header.timescale)
            guard refSize > 0, duration.isFinite, duration > 0,
                  currentOffset <= Int64.max - refSize else {
                return nil
            }
            segments.append(SidxSegment(
                offset: currentOffset,
                size: refSize,
                duration: duration
            ))
            currentOffset += refSize
            pos += 12
        }
        return segments
    }
}
