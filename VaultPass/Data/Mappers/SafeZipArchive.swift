import Compression
import Foundation

/// Reads entries of a ZIP archive held in memory, for import files such as 1Password's .1pux.
///
/// - Security goal: an import file is untrusted. Reading it must not exhaust memory (zip
///   bombs), must not be steered by crafted names (path traversal, duplicates that make two
///   readers see different files) and must never write any of its plaintext to disk. Nothing
///   here creates a file: entries are inflated into memory and returned to the caller.
/// - Format: PKWARE APPNOTE 6.3.x §4.3 (end of central directory, central directory, local
///   headers). Methods 0 (stored) and 8 (raw DEFLATE, RFC 1951, inflated by Apple's
///   Compression framework, `COMPRESSION_ZLIB`). Every entry read is checked against its
///   CRC-32 (ISO 3309 polynomial, as APPNOTE §4.4.7 specifies).
/// - Intentionally NOT supported (the archive is refused): ZIP64, multi-disk archives,
///   encrypted entries, other compression methods, symbolic links, and names that are
///   absolute, contain "..", backslashes or control characters. None occur in a 1Password
///   export; each is a known way to smuggle something past a reader.
/// - Limits: archive size, entry count, size of each inflated entry, total inflated size and
///   compression ratio. Declared sizes are checked before inflating, and inflation stops the
///   moment output passes the declared size, so a lying header cannot bypass the limits.
nonisolated struct SafeZipArchive {
    nonisolated struct Limits: Sendable {
        var maximumArchiveBytes = 512 * 1_024 * 1_024
        var maximumEntries = 20_000
        var maximumEntryBytes = 64 * 1_024 * 1_024
        var maximumTotalBytes = 256 * 1_024 * 1_024
        /// One attached file (`files/`), inflated only when it is uploaded, one at a time.
        var maximumAttachmentBytes = 256 * 1_024 * 1_024
        /// Inflated-to-compressed ratio. Text compresses about 10:1; a bomb, thousands to one.
        var maximumRatio = 200
    }

    nonisolated enum Failure: Error, Equatable {
        case notAnArchive
        case tooLarge
        case tooManyEntries
        case unsupported
        case unsafeName
        case duplicateName
        case corrupt
        case suspiciousCompression
        case entryNotFound
    }

    nonisolated struct Entry: Equatable {
        let name: String
        let method: UInt16
        let crc32: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
        var isDirectory: Bool { name.hasSuffix("/") }
        var isAttachment: Bool { name.hasPrefix("files/") && !isDirectory }
    }

    let entries: [Entry]
    private let data: Data
    private let limits: Limits

    init(data: Data, limits: Limits = Limits()) throws {
        guard data.count <= limits.maximumArchiveBytes else { throw Failure.tooLarge }
        self.data = data
        self.limits = limits
        entries = try Self.centralDirectory(data, limits: limits)
    }

    func entry(named name: String) -> Entry? { entries.first { $0.name == name } }

    /// Inflates one entry into memory, verifying its size and CRC-32.
    func contents(of name: String) throws -> Data {
        guard let entry = entry(named: name) else { throw Failure.entryNotFound }
        return try contents(of: entry)
    }

    func contents(of entry: Entry) throws -> Data {
        // Inflation stops at the declared size, so this bound also holds for an attachment, whose
        // compression ratio is not limited (a blank scan compresses far better than text).
        let limit = entry.isAttachment ? limits.maximumAttachmentBytes : limits.maximumEntryBytes
        guard entry.uncompressedSize <= limit else { throw Failure.tooLarge }
        let header = entry.localHeaderOffset
        guard header >= 0, header <= data.count - 30, uint32(at: header) == 0x0403_4b50 else { throw Failure.corrupt }
        // The local header repeats the method and flags; a mismatch means two views of one file.
        guard uint16(at: header + 8) == entry.method, uint16(at: header + 6) & 0x1 == 0 else { throw Failure.corrupt }
        let start = header + 30 + Int(uint16(at: header + 26)) + Int(uint16(at: header + 28))
        guard start >= header, start <= data.count, entry.compressedSize <= data.count - start else { throw Failure.corrupt }
        let body = data.subdata(in: data.startIndex + start ..< data.startIndex + start + entry.compressedSize)
        var output: Data
        switch entry.method {
        case 0:
            guard entry.compressedSize == entry.uncompressedSize else { throw Failure.corrupt }
            output = body
        case 8:
            output = try inflate(body, expected: entry.uncompressedSize)
        default:
            throw Failure.unsupported
        }
        guard output.count == entry.uncompressedSize, Self.crc32(output) == entry.crc32 else {
            output.wipe()
            throw Failure.corrupt
        }
        return output
    }

    // MARK: - Central directory

    private static func centralDirectory(_ data: Data, limits: Limits) throws -> [Entry] {
        // APPNOTE §4.3.16: the end record is 22 bytes plus a comment of at most 65,535 bytes.
        guard data.count >= 22 else { throw Failure.notAnArchive }
        let reader = SafeZipArchive.Bytes(data)
        let lowest = max(0, data.count - 22 - 65_535)
        var end: Int?
        var position = data.count - 22
        while position >= lowest {
            if reader.uint32(position) == 0x0605_4b50, position + 22 + Int(reader.uint16(position + 20)) == data.count {
                end = position
                break
            }
            position -= 1
        }
        guard let end else { throw Failure.notAnArchive }
        let disk = reader.uint16(end + 4), directoryDisk = reader.uint16(end + 6)
        let onDisk = Int(reader.uint16(end + 8)), total = Int(reader.uint16(end + 10))
        let size = Int(reader.uint32(end + 12)), offset = Int(reader.uint32(end + 16))
        // 0xFFFF / 0xFFFFFFFF mean "see the ZIP64 record", which is not supported.
        guard disk == 0, directoryDisk == 0, onDisk == total, total != 0xFFFF,
              size != 0xFFFF_FFFF, offset != 0xFFFF_FFFF else { throw Failure.unsupported }
        guard total <= limits.maximumEntries else { throw Failure.tooManyEntries }
        guard offset <= end, size <= end - offset else { throw Failure.corrupt }

        var entries: [Entry] = []
        entries.reserveCapacity(total)
        var names = Set<String>()
        var declaredTotal = 0
        var cursor = offset
        for _ in 0..<total {
            guard cursor <= end - 46, reader.uint32(cursor) == 0x0201_4b50 else { throw Failure.corrupt }
            let flags = reader.uint16(cursor + 8)
            let method = reader.uint16(cursor + 10)
            let crc = reader.uint32(cursor + 16)
            let compressed = Int(reader.uint32(cursor + 20))
            let uncompressed = Int(reader.uint32(cursor + 24))
            let nameLength = Int(reader.uint16(cursor + 28))
            let extraLength = Int(reader.uint16(cursor + 30))
            let commentLength = Int(reader.uint16(cursor + 32))
            let entryDisk = reader.uint16(cursor + 34)
            let external = reader.uint32(cursor + 38)
            let local = Int(reader.uint32(cursor + 42))
            let next = cursor + 46 + nameLength + extraLength + commentLength
            guard next <= end else { throw Failure.corrupt }
            guard flags & 0x1 == 0, entryDisk == 0, [0, 8].contains(method),
                  compressed != 0xFFFF_FFFF, uncompressed != 0xFFFF_FFFF, local != 0xFFFF_FFFF else {
                throw Failure.unsupported
            }
            // Unix mode in the high half of the external attributes (APPNOTE §4.4.15).
            let mode = external >> 16
            if reader.uint8(cursor + 5) == 3, mode & 0o170000 == 0o120000 { throw Failure.unsupported }
            let nameBytes = data.subdata(in: data.startIndex + cursor + 46 ..< data.startIndex + cursor + 46 + nameLength)
            guard let name = safeName(nameBytes) else { throw Failure.unsafeName }
            guard names.insert(name).inserted else { throw Failure.duplicateName }
            // Attachments under files/ are inflated one by one, later, and one that is too large
            // is reported instead of refusing the whole file; these limits are for the rest.
            if !name.hasPrefix("files/") {
                guard uncompressed <= limits.maximumEntryBytes else { throw Failure.tooLarge }
                if uncompressed > 0 {
                    guard compressed > 0, uncompressed / compressed <= limits.maximumRatio else {
                        throw Failure.suspiciousCompression
                    }
                }
            }
            guard declaredTotal <= Int.max - uncompressed else { throw Failure.tooLarge }
            declaredTotal += uncompressed
            entries.append(Entry(name: name, method: method, crc32: crc, compressedSize: compressed,
                                 uncompressedSize: uncompressed, localHeaderOffset: local))
            cursor = next
        }
        // Attachments are never held inflated together; the rest must fit the total limit.
        let inflatable = entries.filter { !$0.name.hasPrefix("files/") }.reduce(0) { $0 + $1.uncompressedSize }
        guard inflatable <= limits.maximumTotalBytes else { throw Failure.tooLarge }
        return entries
    }

    /// Accepts relative, "/"-separated UTF-8 names without traversal or control characters.
    static func safeName(_ bytes: Data) -> String? {
        guard !bytes.isEmpty, bytes.count <= 1_024, let name = String(data: bytes, encoding: .utf8),
              !name.hasPrefix("/"), !name.contains("\\"),
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        let components = name.split(separator: "/", omittingEmptySubsequences: false)
        let interior = name.hasSuffix("/") ? components.dropLast() : components[...]
        guard !interior.isEmpty,
              interior.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !(interior.first?.contains(":") ?? false) else { return nil }
        return name
    }

    // MARK: - Inflate

    private func inflate(_ input: Data, expected: Int) throws -> Data {
        var output = Data()
        output.reserveCapacity(min(expected, 1_024 * 1_024))
        var overflow = false
        do {
            let filter = try OutputFilter(.decompress, using: .zlib, bufferCapacity: 65_536) { chunk in
                guard let chunk else { return }
                // Stop as soon as output passes what the header declared.
                guard output.count + chunk.count <= expected else {
                    overflow = true
                    throw Failure.suspiciousCompression
                }
                output.append(chunk)
            }
            var offset = input.startIndex
            while offset < input.endIndex {
                let upper = min(offset + 65_536, input.endIndex)
                try filter.write(input[offset..<upper])
                offset = upper
            }
            try filter.finalize()
        } catch {
            output.wipe()
            throw overflow ? Failure.suspiciousCompression : Failure.corrupt
        }
        return output
    }

    // MARK: - CRC-32

    private static let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: - Little-endian reads (APPNOTE §4.4: all values are little-endian)

    private func uint16(at offset: Int) -> UInt16 { Bytes(data).uint16(offset) }
    private func uint32(at offset: Int) -> UInt32 { Bytes(data).uint32(offset) }

    /// Bounds-checked little-endian reader; out-of-range reads yield 0, which every caller
    /// treats as a malformed archive.
    nonisolated private struct Bytes {
        let data: Data
        init(_ data: Data) { self.data = data }
        func uint8(_ offset: Int) -> UInt8 {
            guard offset >= 0, offset < data.count else { return 0 }
            return data[data.startIndex + offset]
        }
        func uint16(_ offset: Int) -> UInt16 { UInt16(uint8(offset)) | UInt16(uint8(offset + 1)) << 8 }
        func uint32(_ offset: Int) -> UInt32 { UInt32(uint16(offset)) | UInt32(uint16(offset + 2)) << 16 }
    }
}
