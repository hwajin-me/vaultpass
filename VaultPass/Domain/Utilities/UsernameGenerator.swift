import Foundation

/// Local username generation: random word, plus-addressed and catch-all addresses. Uses the
/// injected `RandomnessProvider` (the system CSPRNG in the app) and the same unbiased index
/// selection as `PasswordGenerator` (main-actor isolated, like it). Nothing is stored or logged.
enum UsernameGenerator {
    /// Lowercase letters and digits for address tags, as the Bitwarden generator uses.
    static let tagAlphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
    /// 8 characters of 36: about 41 bits, so tags do not repeat across a user's logins.
    static let tagLength = 8

    enum Problem: Error, Equatable, LocalizedError {
        case invalidEmail
        case invalidDomain
        case noWordList

        var errorDescription: String? {
            switch self {
            case .invalidEmail: "Enter the email address to add tags to in Settings > Generator."
            case .invalidDomain: "Enter your catch-all domain in Settings > Generator."
            case .noWordList: "The word list is missing from this copy of VaultPass."
            }
        }
    }

    /// A word from the EFF large list, optionally capitalized and followed by 4 digits.
    static func randomWord(capitalize: Bool, includeNumber: Bool, includeSymbol: Bool = false, words: [String] = PasswordGenerator.effWordList,
                           provider: RandomnessProvider) throws -> String {
        guard !words.isEmpty else { throw Problem.noWordList }
        var word = words[try PasswordGenerator.uniformIndex(below: words.count, provider: provider)]
        if capitalize { word = word.prefix(1).uppercased() + word.dropFirst() }
        if includeNumber {
            word += String(format: "%04d", try PasswordGenerator.uniformIndex(below: 10_000, provider: provider))
        }
        if includeSymbol {
            let symbols = Array(PasswordGenerator.symbolChars)
            word.append(symbols[try PasswordGenerator.uniformIndex(below: symbols.count, provider: provider)])
        }
        return word
    }

    /// "local+tag@domain" (RFC 5233 subaddressing). A tag already in the configured address is
    /// replaced, not stacked ("alex+shop@x.com" gives "alex+k3x9q2mf@x.com"): two tags would
    /// break the mail filters that sort by tag.
    static func plusAddressed(_ email: String, provider: RandomnessProvider) throws -> String {
        let parts = try emailParts(email)
        let base = parts.local.split(separator: "+", maxSplits: 1).first.map(String.init) ?? parts.local
        return "\(base)+\(try tag(provider))@\(parts.domain)"
    }

    /// "tag@domain" for a domain whose catch-all inbox receives every address.
    static func catchAll(domain: String, provider: RandomnessProvider) throws -> String {
        let trimmed = domain.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@")).lowercased()
        guard isDomain(trimmed) else { throw Problem.invalidDomain }
        return "\(try tag(provider))@\(trimmed)"
    }

    static func tag(_ provider: RandomnessProvider) throws -> String {
        var characters: [Character] = []
        for _ in 0..<tagLength {
            characters.append(tagAlphabet[try PasswordGenerator.uniformIndex(below: tagAlphabet.count, provider: provider)])
        }
        return String(characters)
    }

    private static func emailParts(_ email: String) throws -> (local: String, domain: String) {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let pieces = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard pieces.count == 2, !pieces[0].isEmpty, isDomain(pieces[1].lowercased()) else { throw Problem.invalidEmail }
        return (String(pieces[0]), pieces[1].lowercased())
    }

    /// At least one dot, no spaces, labels not empty.
    private static func isDomain(_ text: String) -> Bool {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty }
            && !text.contains(where: { $0.isWhitespace || $0 == "@" || $0 == "/" })
    }
}
