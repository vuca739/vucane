import Foundation

extension Data {
    /// `count`-relative slice.
    ///
    /// `Data` does not have to be indexed from zero — dropping bytes off the
    /// front moves `startIndex` — so subranges must be built off `startIndex`
    /// rather than off 0. Getting this wrong traps at runtime.
    func slice(from offset: Int, length: Int) -> Data? {
        guard offset >= 0, length >= 0, offset + length <= count else {
            return nil
        }
        let base = startIndex + offset
        return self[base..<(base + length)]
    }

    func byte(at offset: Int) -> UInt8? {
        guard offset >= 0, offset < count else {
            return nil
        }
        return self[startIndex + offset]
    }

    func readBigUInt32(at offset: Int) -> UInt32? {
        guard let bytes = slice(from: offset, length: 4) else {
            return nil
        }
        return bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    func readBigUInt64(at offset: Int) -> UInt64? {
        guard let bytes = slice(from: offset, length: 8) else {
            return nil
        }
        return bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    func readFourCC(at offset: Int) -> String? {
        guard let bytes = slice(from: offset, length: 4) else {
            return nil
        }
        return String(bytes: bytes, encoding: .ascii)
    }
}
