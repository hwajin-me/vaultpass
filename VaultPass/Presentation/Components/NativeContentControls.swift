import SwiftUI

/// Semantic inline feedback; symbol and text communicate status without color alone.
struct InlineNotice: View {
    let message: String
    var isError = false
    var body: some View {
        Label(message, systemImage: isError ? "exclamationmark.triangle" : "info.circle")
            .font(Typography.bannerText)
            .foregroundStyle(isError ? Color.red : Color.secondary)
            .accessibilityLabel(message)
            .task(id: message) {
                if isError { AccessibilityNotification.Announcement(message).post() }
            }
    }
}

struct TrashNotice: View {
    let message: LocalizedStringKey
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.rowHorizontal) {
            Image(systemName: "trash.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Typography.fieldValue)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.rowHorizontal)
        .background(Color.orange.opacity(Opacity.trashBanner(contrast)),
                    in: RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius))
        .accessibilityElement(children: .combine)
    }
}

/// Removable tag uses a real button for keyboard and VoiceOver access.
/// Removable token in editors (linked items). Same capsule metrics and quiet fill as the
/// read-only `ItemLabel`, so tags look alike in the editor and the detail pane.
struct ItemTag: View {
    let title: String
    var symbol = "tag"
    var remove: (() -> Void)?
    /// Outline only, secondary text (`QuietChip`): the detail header, where tags sit beside
    /// the title and must not compete with it.
    var quiet = false
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let content = HStack(spacing: Spacing.small) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(title).lineLimit(1)
            if let remove {
                Button(action: remove) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(ControlLabels.action("Remove", field: title))
            }
        }.font(Typography.fieldLabel)
            .padding(.horizontal, Spacing.badgeHorizontal)
            .padding(.vertical, Spacing.badgeVertical)
        Group {
            if quiet {
                content.modifier(QuietChip())
            } else {
                content.background(Color.secondary.opacity(Opacity.organizationBadge(contrast)), in: .capsule)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A chip that names where something lives (folder, collection, organization, tag): no fill,
/// secondary text and a hairline, so it stays quieter than the tinted type and trait chips.
struct QuietChip: ViewModifier {
    func body(content: Content) -> some View {
        content
            .secondaryText()
            .overlay(Capsule().strokeBorder(Color.platformSeparator, lineWidth: ControlMetrics.cardBorderWidth))
            .contentShape(.capsule)
    }
}

/// Fixed icon sizes match list, attachment, and detail contexts.
enum ItemIconSize { case small, regular, large
    var points: CGFloat {
        switch self {
        case .small: ControlMetrics.iconSmall
        case .regular: ControlMetrics.iconRegular
        case .large: ControlMetrics.iconLarge
        }
    }
}

/// Uses existing favicon loading when supplied; local attachments never trigger a fetch.
struct ItemIcon: View {
    var symbol = "doc"
    var attachment: Image?
    var favicon: FaviconView?
    var size: ItemIconSize = .regular
    var body: some View {
        Group {
            if var favicon = favicon {
                let _ = favicon.size = size.points
                favicon
            }
            else if let attachment { attachment.resizable().scaledToFit() }
            else { Image(systemName: symbol).resizable().scaledToFit().foregroundStyle(.secondary) }
        }.frame(width: size.points, height: size.points).accessibilityHidden(true)
    }
}

/// Attachment metadata and explicit operations. Callers own protected preview/save authorization.
/// Progress is determinate when supplied; nil means no transfer is active.
struct NativeAttachmentRow: View {
    let name: String
    let bytes: Int64
    var symbol = "doc"
    var progress: Double?
    var quickLook: (() -> Void)?
    /// Opens in the default app for the file type.
    var open: (() -> Void)?
    var save: (() -> Void)?
    var remove: (() -> Void)?
    var attachmentID: String?
    @State private var isHovered = false
    @FocusState private var actionFocused: Bool
    var body: some View {
        HStack(spacing: Spacing.headerGap) {
            ItemIcon(symbol: symbol, size: .small)
            VStack(alignment: .leading, spacing: Spacing.compactControlGap) {
                Text(name)
                Text(ControlLabels.fileSize(bytes)).font(Typography.utility).foregroundStyle(.secondary)
                if let progress {
                    ProgressView(value: min(max(progress, 0), 1)).accessibilityLabel("Transfer \(name)")
                }
            }
            Spacer()
            // Inline: icon-only buttons, like Mail's attachment actions, on glass circles while the
            // row is hovered (`RowGlassButtonStyle`); the context menu repeats them with titles.
            HStack(spacing: Spacing.compactControlGap) { actions }
                .buttonStyle(RowGlassButtonStyle(emphasized: isHovered || actionFocused))
                .focused($actionFocused)
        }
        .onHover { isHovered = $0 }
        .contextMenu { actions }
    }
    @ViewBuilder private var actions: some View {
        if let quickLook { Button("Quick Look", systemImage: "eye", action: quickLook).help("Quick Look").accessibilityLabel("Quick Look \(name)") }
        if let open { Button("Open", systemImage: "arrow.up.forward.app", action: open).help("Open").accessibilityLabel("Open \(name)").accessibilityIdentifier(attachmentID.map(AccessibilityID.Attachment.openButton) ?? "") }
        if let save { Button("Save…", systemImage: "square.and.arrow.down", action: save).help("Save to Disk").accessibilityLabel("Save \(name)").accessibilityIdentifier(attachmentID.map(AccessibilityID.Attachment.saveButton) ?? "") }
        if let remove { Button("Remove…", systemImage: "trash", role: .destructive, action: remove).help("Remove").accessibilityLabel("Remove \(name)").accessibilityIdentifier(attachmentID.map(AccessibilityID.Attachment.deleteButton) ?? "").vaultMutationControl() }
    }
}

/// Section heading and optional explanatory footer for grouped Form sections.
struct NativeSectionHeader: View {
    let title: String
    var body: some View { Text(title).accessibilityAddTraits(.isHeader) }
}
/// Footers use the system secondary hierarchy, with no fixed text height.
struct NativeSectionFooter: View {
    let text: String
    var body: some View { Text(text).font(Typography.fieldLabel).foregroundStyle(.secondary) }
}

/// System empty state supports localization, Dynamic Type, and VoiceOver.
struct NativeEmptyState: View {
    let title: String
    var symbol = "tray"
    var message = ""
    var body: some View { ContentUnavailableView(title, systemImage: symbol, description: Text(message)) }
}

/// Sheet action layer; content fields stay in the grouped Form above this bar.
struct BottomActionBar: View {
    let primaryTitle: String
    var enabled = true
    /// The primary action is running (e.g. "Saving…"): a spinner beside the buttons shows the
    /// wait is work in progress, not a frozen window.
    var busy = false
    let cancel: () -> Void
    let perform: () -> Void
    var body: some View {
        GlassEffectContainer(spacing: Spacing.headerGap) {
            HStack(spacing: Spacing.headerGap) {
                Spacer()
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        // The button title already says what is happening; VoiceOver hears it there.
                        .accessibilityHidden(true)
                }
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                    .modifier(FloatingActionStyle())
                Button(primaryTitle, action: perform).keyboardShortcut(.defaultAction)
                    .modifier(FloatingActionStyle(prominent: true)).disabled(!enabled)
            }
        }.padding(Spacing.rowHorizontal)
    }
}

private struct ContentControlsPreview: View {
    var body: some View {
        VStack {
            Form {
                Section {
                    ItemTag(title: "Work", remove: {})
                    ItemIcon(symbol: "key")
                    NativeAttachmentRow(name: "Example.txt", bytes: 1024, progress: 0.5,
                                        quickLook: {}, save: {}, remove: {})
                    InlineNotice(message: "Changes have not been saved")
                    InlineNotice(message: "A name is required", isError: true)
                    FieldRowView(label: "Username", value: "example", itemId: "preview", onCopy: { _ in })
                } header: { NativeSectionHeader(title: "Item") }
                  footer: { NativeSectionFooter(text: "Stored securely in your vault") }
            }.formStyle(.grouped)
            NativeEmptyState(title: "No items", message: "Add an item to get started.")
            BottomActionBar(primaryTitle: "Save", cancel: {}, perform: {})
        }.frame(width: ControlMetrics.previewWidth)
    }
}
#Preview("Content · Light") { ContentControlsPreview().preferredColorScheme(.light) }
#Preview("Content · Dark") { ContentControlsPreview().preferredColorScheme(.dark) }

/// Native grouped detail section retaining the established header identifiers.
struct NativeDetailSection<Content: View>: View {
    private let title: String?
    private let headerActions: AnyView
    private let content: Content
    /// A collapsible section: a click on the title (or the space beside it) toggles it, as its
    /// chevron does.
    private let onTitleTap: (() -> Void)?
    init(_ title: String? = nil, onTitleTap: (() -> Void)? = nil, @ViewBuilder headerActions: () -> some View = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.onTitleTap = onTitleTap
        self.headerActions = AnyView(headerActions())
        self.content = content()
    }
    var body: some View {
        Section {
            content
        } header: {
            if let title, !title.trimmingCharacters(in: .whitespaces).isEmpty {
                HStack {
                    HStack {
                        Text(title)
                            .font(Typography.sectionHeader.weight(.semibold))
                            .foregroundStyle(.primary)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier(AccessibilityID.Detail.cardHeader(title))
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { onTitleTap?() }
                    headerActions
                }
                .textCase(nil)
            }
        }
    }
}

/// Large Type: one big character per cell with its position underneath, so a password or code
/// can be read across a room or typed on another device. Digits and symbols are tinted and
/// labelled for VoiceOver. Closes on Escape, on lock and when the app goes inactive.
struct LargeTypeView: View {
    let title: String
    let value: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    private var characters: [Character] { Array(value) }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.rowHorizontal) {
            #if os(macOS)
            Text(title).font(Typography.sectionHeader).accessibilityAddTraits(.isHeader)
            #endif
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: ControlMetrics.largeTypeCell), spacing: Spacing.small)],
                          spacing: Spacing.headerGap) {
                    ForEach(characters.indices, id: \.self) { index in
                        VStack(spacing: Spacing.compact) {
                            Text(String(characters[index]))
                                .font(Typography.largeType)
                                .foregroundStyle(characters[index].isNumber ? Color.blue
                                                 : characters[index].isLetter ? Color.primary : Color.orange)
                            Text("\(index + 1)")
                                .font(Typography.utility.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .frame(minWidth: ControlMetrics.largeTypeCell)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(index + 1): \(Self.spoken(characters[index]))")
                    }
                }
            }
            #if os(macOS)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            #endif
        }
        .padding(Spacing.pageMargin)
        #if os(macOS)
        .frame(minWidth: ControlMetrics.editorMinWidth, minHeight: ControlMetrics.compactSheetWidth)
        #endif
        .sheetActions(title: title, cancel: EmptyView(), confirm: Button("Done") { dismiss() })
        .onChange(of: phase) { if phase != .active { dismiss() } }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in dismiss() }
        .onReceive(NotificationCenter.default.publisher(for: PlatformActivity.didResignActive)) { _ in dismiss() }
    }

    static func spoken(_ character: Character) -> String {
        if character.isUppercase { return "capital \(character)" }
        if character.isLetter || character.isNumber { return String(character) }
        if character == " " { return "space" }
        return "symbol \(character)"
    }
}
