import SwiftUI

// MARK: - ItemRowView

/// A single row in the item list: icon, name, subtitle and status symbols.
///
/// Everything shown comes from a precomputed `ItemListRow` (see `ItemListModel.swift`), so the
/// body does no metadata or template parsing.
///
/// FR-021 type-specific subtitle · FR-022 favorite indicator · FR-009 favicon with fallback
struct ItemRowView: View {

    @Environment(\.colorSchemeContrast) private var contrast
    let row: ItemListRow
    let faviconLoader: FaviconLoader
    var searchQuery: String? = nil

    init(row: ItemListRow, faviconLoader: FaviconLoader, searchQuery: String? = nil) {
        self.row = row
        self.faviconLoader = faviconLoader
        self.searchQuery = searchQuery
    }

    /// Convenience for short lists (menu bar panel, Trash) that are not precomputed.
    init(item: VaultItem, faviconLoader: FaviconLoader, searchQuery: String? = nil, orgName: String? = nil) {
        self.init(row: ItemListRow(item: item, orgName: orgName), faviconLoader: faviconLoader, searchQuery: searchQuery)
    }

    var body: some View {
        // Parsed once per redraw, for the title and the subtitle.
        let words = searchQuery.flatMap { $0.isEmpty ? nil : Self.highlightWords(in: $0) }
        return HStack(spacing: Spacing.itemRowGap) {
            VaultItemIcon(row: row, faviconLoader: faviconLoader, size: Spacing.itemRowIconSize)

            VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                styled(row.name.isEmpty ? "Untitled" : row.name, words: words)
                    .font(Typography.listTitle)
                    .lineLimit(1)
                if let subtitle = displayedSubtitle {
                    styled(subtitle, words: words)
                        .font(Typography.listSubtitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            statusSymbols.fixedSize()
        }
        .padding(.vertical, Spacing.listRowVertical)
        // One VoiceOver element: "Alpha Bank, user-alpha, Favorite, Shared".
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.name.isEmpty ? "Untitled" : row.name)
        .accessibilityValue(accessibilityValue)
    }

    @ViewBuilder
    private var statusSymbols: some View {
        HStack(spacing: Spacing.small) {
            if row.hasPasskey { ItemLabel(kind: .passkey, compact: true) }
            if row.hasFiles { ItemLabel(kind: .attachments, compact: true) }
            if let org = row.orgName { ItemLabel(kind: .organization(org), compact: true) }
            if row.item.reprompt != 0 { ItemLabel(kind: .reprompt, compact: true) }
            if row.item.isFavorite { ItemLabel(kind: .favorite, compact: true) }
        }
        .imageScale(.small)
        .foregroundStyle(.secondary)
    }

    /// The subtitle, followed by where a search matched ("Matched in Notes").
    private var displayedSubtitle: String? {
        let parts = [row.subtitle, row.matchSummary].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var accessibilityValue: String {
        var parts: [String] = []
        if let subtitle = displayedSubtitle { parts.append(subtitle) }
        if row.item.isFavorite { parts.append("Favorite") }
        if row.hasPasskey { parts.append("Passkey") }
        if row.hasFiles { parts.append("Attachments") }
        if let org = row.orgName { parts.append("Shared in \(org)") }
        if row.item.reprompt != 0 { parts.append("Master password re-prompt") }
        return parts.joined(separator: ", ")
    }

    private func styled(_ text: String, words: [String]?) -> Text {
        guard let words, !words.isEmpty else { return Text(verbatim: text) }
        return Text(Self.highlightedText(text, words: words))
    }

    /// Returns an `AttributedString` with the first case-insensitive match of `query` rendered in bold.
    /// Bolds the first match of each search word (case, accent and width insensitive, like the
    /// search itself). Operators such as `type:login` are not words and are not highlighted.
    static func highlightedText(_ text: String, query: String) -> AttributedString {
        highlightedText(text, words: highlightWords(in: query))
    }

    /// `highlightedText(_:query:)` with the query's words already parsed.
    static func highlightedText(_ text: String, words: [String]) -> AttributedString {
        var result = AttributedString(text)
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        for word in words {
            guard let range = text.range(of: word, options: options) else { continue }
            let lower = text.distance(from: text.startIndex, to: range.lowerBound)
            let upper = text.distance(from: text.startIndex, to: range.upperBound)
            let start = result.index(result.startIndex, offsetByCharacters: lower)
            let end   = result.index(result.startIndex, offsetByCharacters: upper)
            result[start..<end].inlinePresentationIntent = .stronglyEmphasized
        }
        return result
    }

    /// Search words of `query`: quoted phrases stay whole, operators are dropped.
    static func highlightWords(in query: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quoted = false
        func flush() {
            let word = current.trimmingCharacters(in: .whitespaces)
            current = ""
            guard !word.isEmpty else { return }
            if !quoted, let colon = word.firstIndex(of: ":"),
               SearchOperators.keys.contains(word[..<colon].lowercased()) { return }
            words.append(word)
        }
        for character in query {
            if character == "\"" || character == "“" || character == "”" {
                flush(); quoted.toggle()
            } else if character.isWhitespace, !quoted {
                flush()
            } else {
                current.append(character)
            }
        }
        flush()
        // Longest first, so a longer word is not hidden inside a shorter one's bold range.
        return words.sorted { $0.count > $1.count }
    }
}

// MARK: - VaultItemIcon

/// The one icon used for an item everywhere (list, codes, detail header, menu bar panel):
/// custom icon, else favicon (logins), else a letter monogram (logins without a favicon),
/// else the type or template symbol on a neutral tile.
struct VaultItemIcon: View {
    let row: ItemListRow
    let faviconLoader: FaviconLoader
    var size: CGFloat = Spacing.itemRowIconSize
    var loadMetadataIcon: ((URL) async -> Data?)? = nil
    /// See `ItemMetadataIcon.onFailure`.
    var onIconFailure: ((String?) -> Void)? = nil

    var body: some View {
        Group {
            if let icon = row.customIcon {
                ItemMetadataIcon(icon: icon, load: loadMetadataIcon, item: row.item, fallbackSymbol: row.symbol,
                                 size: size, faviconLoader: faviconLoader,
                                 fallbackDomain: row.host, fallbackType: row.type,
                                 fallbackMonogram: row.type == .login ? row.monogram : nil, onFailure: onIconFailure)
            } else {
                switch row.automaticIcon {
                case .website(let domain):
                    FaviconView(domain: domain, itemType: row.type, loader: faviconLoader, size: size,
                                monogram: row.monogram)
                case .text(let text):
                    SymbolTile(symbol: "", size: size)
                        .overlay { Text(text).font(Typography.listSubtitle).minimumScaleFactor(0.5).lineLimit(1) }
                case .symbol(let symbol):
                    SymbolTile(symbol: symbol, size: size)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Type symbol on a quiet rounded tile, the same footprint as a favicon or monogram.
struct SymbolTile: View {
    let symbol: String
    var size: CGFloat = Spacing.itemRowIconSize
    var body: some View {
        RoundedRectangle(cornerRadius: size * ControlMetrics.monogramCornerRadius / Spacing.itemRowIconSize, style: .continuous)
            .fill(.quaternary)
            .overlay {
                if !symbol.isEmpty {
                    Image(systemName: symbol)
                        .resizable().scaledToFit()
                        .padding(size * 0.22)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Letter tile for a login without a favicon.
struct MonogramTile: View {
    let monogram: Monogram
    var size: CGFloat = Spacing.itemRowIconSize

    /// Decorative (hidden from VoiceOver); the name next to it carries the meaning.
    static let palette: [Color] = [.blue, .indigo, .purple, .pink, .red, .orange, .green, .teal]

    var body: some View {
        RoundedRectangle(cornerRadius: size * ControlMetrics.monogramCornerRadius / Spacing.itemRowIconSize, style: .continuous)
            .fill(Self.palette[monogram.tint % Self.palette.count].gradient)
            .overlay {
                Text(monogram.letter)
                    .font(.system(size: size * 0.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

#if DEBUG
#Preview("Item Row View") {
    CanvasPreview { data in
        ItemRowView(row: ItemListRow(item: data.items[0], orgName: "Atlas"), faviconLoader: data.container.faviconLoader, searchQuery: "Atlas")
    }
}
#endif
