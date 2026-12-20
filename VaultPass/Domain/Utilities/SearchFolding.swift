import Foundation

/// Text normalization shared by the search index, the query parser and the on-demand scan of
/// concealed fields. Every haystack and every needle uses the same folding rules, so matching
/// is a plain byte search on UTF-8 afterwards.
///
/// Folding is deliberately lenient (a search, not an equality test):
/// - case, diacritics and width (Unicode TR #30 style folding via Foundation): "É" = "e",
///   "ＡＢＣ" = "abc", halfwidth "ｶ" = "カ";
/// - katakana is folded to hiragana, so "カード" and "かーど" match each other;
/// - Japanese voicing marks are dropped, so "が" also matches "か" (and "ｶﾞ");
/// - the result is NFC, so Hangul stays in precomposed syllables whatever the source form
///   (file names copied from Finder arrive decomposed).
nonisolated enum SearchFolding {
    /// Separates fields inside one index buffer. `fold` never emits it, so a match can never
    /// span two fields.
    static let fieldSeparator: UInt8 = 0x1F

    static func fold(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        // ASCII fast path: control characters (line breaks, the field separator) become spaces,
        // exactly as in the scalar pass below, so a quoted phrase spans a line break either way.
        if folded.utf8.allSatisfy({ $0 < 0x80 }) {
            guard folded.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return folded }
            return String(decoding: folded.utf8.map { $0 < 0x20 || $0 == 0x7F ? 0x20 : $0 }, as: UTF8.self)
        }
        // Work on the canonical decomposition so the kana voicing marks are separate scalars
        // whatever order width and diacritic folding were applied in ("ﾄﾞ" and "ド" both end
        // up as "と"), then recompose (NFC) so Hangul is in syllables again.
        let scalars = Array(folded.decomposedStringWithCanonicalMapping.unicodeScalars)
        var output = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            switch scalar.value {
            case 0x3099...0x309C, 0xFF9E, 0xFF9F:
                // Kana voicing marks, combining, spacing or halfwidth (width folding leaves
                // "ﾞ" and "ﾟ" as separate characters, so "ﾄﾞ" must lose its mark here too).
                continue
            case 0x30A1...0x30F6, 0x30FD, 0x30FE:
                // Katakana → hiragana (the blocks are parallel, 0x60 apart).
                output.append(Unicode.Scalar(scalar.value - 0x60) ?? scalar)
            case 0x1100...0x1112 where !(index + 1 < scalars.count && (0x1161...0x1175).contains(scalars[index + 1].value)):
                // A lone conjoining initial consonant is the same letter as the compatibility
                // jamo people type; one followed by a vowel is part of a syllable.
                output.append(Unicode.Scalar(Hangul.compatibilityInitials[Int(scalar.value - 0x1100)]) ?? scalar)
            case 0x00...0x1F, 0x7F:
                output.append(" ")
            default:
                output.append(scalar)
            }
        }
        return String(output).precomposedStringWithCanonicalMapping
    }

    static func foldedBytes(_ text: String) -> [UInt8] {
        // The index needs bytes, not a second String. For ASCII the only transformations
        // are lowercasing A-Z and replacing controls (including our separator) with spaces.
        // Skip the temporary ASCII buffer for fields starting with a non-ASCII scalar.
        guard let first = text.utf8.first else { return [] }
        if first >= 128 { return Array(fold(text).utf8) }
        var bytes = Array(text.utf8)
        let ascii = bytes.withUnsafeMutableBufferPointer { buffer in
            var i = 0
            while i < buffer.count {
                let byte = buffer[i]
                if byte >= 128 { return false }
                if byte >= 65 && byte <= 90 { buffer[i] = byte + 32 }
                else if byte < 32 || byte == 127 { buffer[i] = 32 }
                i += 1
            }
            return true
        }
        return ascii ? bytes : Array(fold(text).utf8)
    }

    // MARK: - Korean initial consonants (초성)

    nonisolated enum Hangul {
        /// Compatibility jamo for the 19 initial consonants, in Unicode syllable order
        /// (Unicode §3.12, "Conjoining Jamo Behavior"): ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ.
        static let compatibilityInitials: [UInt32] = [
            0x3131, 0x3132, 0x3134, 0x3137, 0x3138, 0x3139, 0x3141, 0x3142, 0x3143, 0x3145,
            0x3146, 0x3147, 0x3148, 0x3149, 0x314A, 0x314B, 0x314C, 0x314D, 0x314E,
        ]
        static let initialSet = Set(compatibilityInitials)
        static let syllables: ClosedRange<UInt32> = 0xAC00...0xD7A3
        /// Syllables per initial consonant: 21 vowels × 28 finals.
        static let syllablesPerInitial: UInt32 = 588
    }

    /// Replaces every Hangul syllable with its initial consonant; every other byte is kept.
    /// Both are three UTF-8 bytes long, so offsets in the projection equal offsets in the
    /// input, which lets a match found in the projection be verified against the original.
    /// Nil when the input has no syllable (the projection would equal the input).
    static func initialConsonantProjection(_ bytes: [UInt8]) -> [UInt8]? {
        var output: [UInt8]?
        var index = 0
        while index + 2 < bytes.count {
            let lead = bytes[index]
            guard (0xEA...0xED).contains(lead) else {
                index += 1
                continue
            }
            let scalar = UInt32(lead & 0x0F) << 12 | UInt32(bytes[index + 1] & 0x3F) << 6 | UInt32(bytes[index + 2] & 0x3F)
            if Hangul.syllables.contains(scalar) {
                if output == nil { output = bytes }
                let initial = Hangul.compatibilityInitials[Int((scalar - Hangul.syllables.lowerBound) / Hangul.syllablesPerInitial)]
                output![index] = 0xE0 | UInt8(initial >> 12)
                output![index + 1] = 0x80 | UInt8((initial >> 6) & 0x3F)
                output![index + 2] = 0x80 | UInt8(initial & 0x3F)
            }
            index += 3
        }
        return output
    }

    /// True when a folded needle contains a compatibility initial consonant (ㄱ … ㅎ).
    static func containsInitialConsonant(_ folded: String) -> Bool {
        folded.unicodeScalars.contains { Hangul.initialSet.contains($0.value) }
    }

    /// Byte ranges of the Hangul syllables in a folded needle; a projection match must agree
    /// with the original text exactly there ("국ㅁ" finds "국민", not "각문").
    static func syllableRanges(_ bytes: [UInt8]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var index = 0
        while index + 2 < bytes.count {
            let lead = bytes[index]
            if (0xEA...0xED).contains(lead) {
                let scalar = UInt32(lead & 0x0F) << 12 | UInt32(bytes[index + 1] & 0x3F) << 6 | UInt32(bytes[index + 2] & 0x3F)
                if Hangul.syllables.contains(scalar) { ranges.append(index..<index + 3) }
                index += 3
            } else {
                index += 1
            }
        }
        return ranges
    }

    // MARK: - Numbers

    /// Folded text reduced to its digits, so "4242-4242", "4242 4242" and "(4242) 4242" are the
    /// same number. Separators that people write inside numbers are dropped; any other character
    /// ends the number, so unrelated numbers never join ("Room 12, floor 34" ≠ "1234").
    static func digitRuns(_ folded: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        var index = 0
        while index < folded.count {
            let byte = folded[index]
            switch byte {
            case 0x30...0x39:
                output.append(byte)
            case 0x20, 0x2D, 0x2E, 0x2F, 0x28, 0x29, 0x2B:   // space - . / ( ) +
                break
            case 0xE2 where index + 2 < folded.count && folded[index + 1] == 0x80 && (0x90...0x95).contains(folded[index + 2]):
                index += 2                                  // U+2010…U+2015 hyphens and dashes
            default:
                if let last = output.last, last != fieldSeparator { output.append(fieldSeparator) }
            }
            index += 1
        }
        if output.last == fieldSeparator { output.removeLast() }
        return output
    }

    // MARK: - Byte search

    /// First occurrence of `needle` in `haystack` at or after `start` (memmem, so the scan of a
    /// 5,000-item vault with long notes stays in optimized C even in Debug builds).
    static func find(_ needle: [UInt8], in haystack: [UInt8], from start: Int = 0) -> Int? {
        guard !needle.isEmpty, start >= 0, haystack.count - start >= needle.count else { return nil }
        return haystack.withUnsafeBytes { hay -> Int? in
            needle.withUnsafeBytes { pin -> Int? in
                guard let hayBase = hay.baseAddress, let pinBase = pin.baseAddress,
                      let hit = memmem(hayBase + start, hay.count - start, pinBase, pin.count) else { return nil }
                return hayBase.distance(to: UnsafeRawPointer(hit))
            }
        }
    }

    static func contains(_ needle: [UInt8], in haystack: [UInt8]) -> Bool {
        find(needle, in: haystack) != nil
    }
}
