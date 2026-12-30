import SwiftUI

// MARK: - Labels

/// Field labels with the term printed on the document, e.g. "Individual Number (個人番号)", so
/// the user can match a field to the card in their hand.
nonisolated enum DocumentLabels {
    static func label(for field: ItemTemplate.Field) -> String {
        guard let hint = field.hint, !hint.isEmpty else { return field.label }
        return "\(field.label) (\(hint))"
    }

    static func label(_ base: String, template: ItemTemplate?, field: ItemTemplate.NativeIdentityField) -> String {
        guard let hint = template?.nativeHint(field), !hint.isEmpty else { return base }
        return "\(base) (\(hint))"
    }
}

// MARK: - Menu order

/// Order of the "Identity Documents" submenu: documents of the user's region first, then the
/// international ones, then other regions'.
nonisolated enum DocumentMenu {
    static func regionCode(of template: ItemTemplate) -> String? {
        switch template {
        case .jpMyNumberCard, .jpResidenceCard, .jpDriversLicense: "JP"
        case .krDriversLicense, .krResidentRegistrationCard: "KR"
        default: nil
        }
    }

    static func ordered(region: String?) -> [ItemTemplate] {
        let documents = ItemTemplate.documents
        let local = documents.filter { region != nil && regionCode(of: $0) == region }
        let international = documents.filter { regionCode(of: $0) == nil }
        let other = documents.filter { !local.contains($0) && !international.contains($0) }
        return local + international + other
    }

    /// Templates that are not identity documents, for the rest of the New Item menu.
    static var otherTemplates: [ItemTemplate] {
        ItemTemplate.allCreatable.filter { !ItemTemplate.documents.contains($0) }
    }

    @MainActor static var currentRegion: String? { Locale.current.region?.identifier }
}

// MARK: - Expiry

/// Validity of a document by its earliest expiry date. Shown with a symbol and words, never
/// colour alone.
nonisolated struct DocumentExpiry: Equatable {
    nonisolated enum State: Equatable { case valid, expiresSoon, expired }

    let state: State
    let date: Date
    /// The field that ends first ("Card Expiry", "Period of Stay").
    let label: String
    let isOnlyExpiry: Bool

    static func status(template: ItemTemplate, fields: [CustomField], now: Date = Date()) -> DocumentExpiry? {
        let dates = template.expiryDates(in: fields)
        guard let first = dates.first else { return nil }
        let calendar = ItemTemplate.dateCalendar
        let today = calendar.startOfDay(for: now)
        let soon = calendar.date(byAdding: .month, value: template.expiringSoonMonths, to: today) ?? today
        let state: State = first.date < today ? .expired : (first.date < soon ? .expiresSoon : .valid)
        return DocumentExpiry(state: state, date: first.date, label: first.field.label, isOnlyExpiry: dates.count == 1)
    }

    var symbol: String {
        switch state {
        case .valid: "checkmark.seal"
        case .expiresSoon: "exclamationmark.triangle"
        case .expired: "xmark.octagon"
        }
    }

    func text(locale: Locale = .current) -> String {
        let day = ItemTemplate.formattedDate(ItemTemplate.isoDate(date), locale: locale)
        let subject = isOnlyExpiry ? "" : "\(label): "
        switch state {
        case .valid: return "\(subject)Valid until \(day)"
        case .expiresSoon: return "\(subject)Expires soon, on \(day)"
        case .expired: return "\(subject)Expired on \(day)"
        }
    }
}

/// The expiry line of a document card. Tint adds emphasis; the symbol and text carry meaning.
struct DocumentExpiryRow: View {
    let expiry: DocumentExpiry
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Label(expiry.text(), systemImage: expiry.symbol)
            .font(Typography.fieldLabel)
            .foregroundStyle(tint)
            .padding(.vertical, Spacing.formRowVertical)
            .accessibilityLabel(expiry.text())
    }

    private var tint: Color {
        switch expiry.state {
        case .valid: .secondary
        case .expiresSoon: contrast == .increased ? .primary : .orange
        case .expired: contrast == .increased ? .primary : .red
        }
    }
}

#if DEBUG
#Preview("Identity Documents") {
    DocumentExpiryRow(expiry: .init(state: .expired, date: .now, label: "Passport", isOnlyExpiry: true))
}
#endif
