import Foundation

/// Pure fallback selection. Callers render custom icons first and send websites only
/// through FaviconLoader, whose privacy policy remains authoritative.
nonisolated enum ItemAutomaticIcon: Equatable {
    case website(String)
    case text(String)
    case symbol(String)

    static func choose(type: ItemType, websites: [String] = [], name: String,
                       brand: String? = nil, symbol: String? = nil) -> Self {
        if let host = websiteHost(in: websites) { return .website(host) }
        if type == .card, let brand = brand?.trimmingCharacters(in: .whitespacesAndNewlines), !brand.isEmpty {
            return .text(String(brand.prefix(16)).uppercased())
        }
        if type == .identity {
            // The first letter or digit of each word: "Discord (디스코드)" is "D디", not "D(".
            let initials = name.split(whereSeparator: { $0.isWhitespace })
                .compactMap { $0.first { $0.isLetter || $0.isNumber } }.prefix(2)
            if !initials.isEmpty { return .text(String(initials).uppercased()) }
        }
        return .symbol(symbol ?? type.sfSymbol)
    }

    static func websiteHost(in websites: [String]) -> String? {
        for website in websites {
            let trimmed = website.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = trimmed.contains(":") ? trimmed : "https://" + trimmed
            guard let url = URL(string: candidate),
                  let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
                  let host = url.host, !host.isEmpty else { continue }
            return host
        }
        return nil
    }
}
