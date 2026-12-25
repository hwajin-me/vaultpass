import Foundation

/// Pure-Swift password and passphrase generator.
/// Receives randomness via `RandomnessProvider` injection — no Security.framework dependency.
struct PasswordGenerator {

    // MARK: - Limits

    /// Password lengths the generator makes. Bitwarden's generator policy allows up to 128.
    nonisolated static let lengthRange = 5...128
    /// Passphrase word counts. Up to 20, so Bitwarden's largest word-count policy (20) is met.
    nonisolated static let wordCountRange = 3...20

    // MARK: - Character sets

    private static let uppercaseChars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    private static let lowercaseChars = Array("abcdefghijklmnopqrstuvwxyz")
    private static let digitChars     = Array("0123456789")
    static let symbolChars    = Array("!@#$%^&*()_+-=[]{}|;':\",.<>?/")
    private static let ambiguousChars: Set<Character> = ["0", "O", "I", "l", "1", "|"]

    // MARK: - EFF word list (loaded once, cached)

    static let effWordList: [String] = {
        guard let url = Bundle.main.url(forResource: "eff-large-wordlist", withExtension: "txt"),
              let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        return contents.components(separatedBy: .newlines).filter { !$0.isEmpty }
    }()

    // MARK: - Password generation

    /// Generates a random character-based password.
    /// - Throws: If the randomness provider fails.
    func generatePassword(config: PasswordGeneratorConfig, provider: RandomnessProvider) throws -> String {
        // Build enabled character sets, each with how many of its characters are guaranteed:
        // one, or an organization policy's minimum for digits and symbols.
        var sets: [(chars: [Character], minimum: Int)] = []
        if config.includeUppercase { sets.append((Self.uppercaseChars, 1)) }
        if config.includeLowercase { sets.append((Self.lowercaseChars, 1)) }
        if config.includeDigits    { sets.append((Self.digitChars, max(1, config.minimumDigits))) }
        if config.includeSymbols   { sets.append((Self.symbolChars, max(1, config.minimumSymbols))) }

        // Guard: at least one set must be enabled.
        if sets.isEmpty {
            sets.append((Self.lowercaseChars, 1))
        }

        // Filter ambiguous characters if requested.
        if config.avoidAmbiguous {
            sets = sets.map { ($0.chars.filter { !Self.ambiguousChars.contains($0) }, $0.minimum) }
            // Remove any sets that became empty after filtering.
            sets = sets.filter { !$0.chars.isEmpty }
            if sets.isEmpty {
                sets.append((Self.lowercaseChars.filter { !Self.ambiguousChars.contains($0) }, 1))
            }
        }

        // Long enough for every guaranteed character. Guarantees that cannot fit are refused,
        // never silently dropped: a password missing required characters would be rejected
        // by the site or break the organization's rule.
        let guaranteed = sets.reduce(0) { $0 + $1.minimum }
        guard guaranteed <= Self.lengthRange.upperBound else { throw PasswordGeneratorError.requirementsExceedLimit }
        let length = max(Self.lengthRange.lowerBound, min(Self.lengthRange.upperBound, max(config.length, guaranteed)))
        let pool = sets.flatMap(\.chars)

        // 1. Pick the guaranteed characters from each enabled set.
        var result: [Character] = []
        for set in sets {
            for _ in 0..<set.minimum {
                result.append(set.chars[try Self.uniformIndex(below: set.chars.count, provider: provider)])
            }
        }

        // 2. Fill remaining slots from the full pool.
        let remaining = length - result.count
        for _ in 0..<max(0, remaining) {
            result.append(pool[try Self.uniformIndex(below: pool.count, provider: provider)])
        }

        // 3. Fisher-Yates shuffle using provider bytes.
        for i in stride(from: result.count - 1, through: 1, by: -1) {
            result.swapAt(i, try Self.uniformIndex(below: i + 1, provider: provider))
        }

        return String(result)
    }

    // MARK: - Passphrase generation

    /// Generates a word-based passphrase from the EFF Large Wordlist.
    /// - Throws: If the randomness provider fails.
    func generatePassphrase(config: PasswordGeneratorConfig, provider: RandomnessProvider) throws -> String {
        // More words than the generator makes is refused rather than cut down: a shorter
        // passphrase than asked for (by a policy) must not pass as compliant.
        guard config.wordCount <= Self.wordCountRange.upperBound else { throw PasswordGeneratorError.requirementsExceedLimit }
        let wordCount = max(Self.wordCountRange.lowerBound, config.wordCount)
        let wordList = Self.effWordList
        guard !wordList.isEmpty else { return "" }

        var words: [String] = []
        for _ in 0..<wordCount {
            var word = wordList[try Self.uniformIndex(below: wordList.count, provider: provider)]
            if config.capitalize {
                word = word.prefix(1).uppercased() + word.dropFirst()
            }
            words.append(word)
        }

        // Append a random digit to one randomly chosen word if requested.
        if config.includeNumber {
            let wordIndex = try Self.uniformIndex(below: words.count, provider: provider)
            let digit = try Self.uniformIndex(below: 10, provider: provider)
            words[wordIndex] += String(digit)
        }

        return words.joined(separator: config.separator)
    }
}

// MARK: - Unbiased selection

/// The randomness source kept returning values in the rejected range.
enum PasswordGeneratorError: Error, Equatable, LocalizedError {
    case randomnessExhausted
    /// The required characters or words exceed what the generator makes (128 characters,
    /// 20 words).
    case requirementsExceedLimit

    var errorDescription: String? {
        switch self {
        case .randomnessExhausted: "The system random number source did not respond as expected."
        case .requirementsExceedLimit:
            "The required characters or words are more than VaultPass can generate (128 characters or 20 words)."
        }
    }
}

extension PasswordGenerator {

    /// Draws attempts before giving up on a source. Each draw is rejected with probability
    /// below 1/2 (in practice under 0.1% for these bounds), so a healthy CSPRNG never gets here;
    /// a stuck source fails loudly instead of hanging the generator.
    private static let maxDraws = 64

    /// Returns a uniformly distributed index in `0..<bound`.
    ///
    /// Security goal: every character and word is equally likely. `random % bound` over-weights
    /// the low values whenever `bound` doesn't divide the source range (e.g. 3,328 of the 7,776
    /// EFF words would get 9 of 65,536 values instead of 8), which leaks entropy.
    /// Algorithm: rejection sampling over 16-bit draws — values at or above the largest multiple
    /// of `bound` are discarded and redrawn, so the remaining range divides evenly.
    static func uniformIndex(below bound: Int, provider: RandomnessProvider) throws -> Int {
        precondition(bound > 0 && bound <= 1 << 16, "bound must fit a 16-bit draw")
        if bound == 1 { return 0 }
        let range = 1 << 16
        let limit = range - range % bound
        for _ in 0..<maxDraws {
            let bytes = try provider.randomBytes(count: 2)
            let value = Int(bytes[0]) << 8 | Int(bytes[1])
            if value < limit { return value % bound }
        }
        throw PasswordGeneratorError.randomnessExhausted
    }
}
