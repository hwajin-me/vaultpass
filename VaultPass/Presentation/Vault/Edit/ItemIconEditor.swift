import PhotosUI
import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

// MARK: - Dropped and pasted images

/// An image dropped on the icon or pasted. Files are read only after their size is checked;
/// decoding happens later, off the main actor, in `AttachmentIconService.process`.
nonisolated struct IconImagePayload: Transferable, Sendable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            IconImagePayload(data: try AttachmentIconService.readSource(received.file))
        }
        DataRepresentation(importedContentType: .image) { data in
            guard data.count <= AttachmentIconService.Limits.sourceBytes else {
                throw AttachmentIconService.IconError.sourceTooLarge
            }
            return IconImagePayload(data: data)
        }
    }
}

// MARK: - Preview

/// The icon as it will be stored: a just-chosen image, the custom icon, or the fallback tile.
struct ItemIconPreview: View {
    let value: String
    var localImage: PlatformImage?
    var pendingImage: Data?
    var item: VaultItem?
    let fallbackSymbol: String
    let size: CGFloat

    @Environment(\.itemFaviconLoader) private var faviconLoader

    var body: some View {
        Group {
            if let image = shownImage {
                Image(platformImage: image).resizable().scaledToFit().frame(width: size, height: size)
            } else if let icon = ItemMetadata.parseIcon(value) {
                ItemMetadataIcon(icon: icon, load: nil, item: item, fallbackSymbol: fallbackSymbol, size: size,
                                 faviconLoader: faviconLoader)
            } else if let item, let faviconLoader {
                // No icon chosen: the automatic one (website icon, monogram or type), as the
                // list and detail show it, not a generic type symbol.
                VaultItemIcon(row: ItemListRow(item: item, orgName: nil), faviconLoader: faviconLoader, size: size)
            } else {
                SymbolTile(symbol: fallbackSymbol, size: size)
            }
        }
        .accessibilityHidden(true)
    }

    /// A chosen image is shown only while it is still the icon (a symbol chosen later wins).
    private var shownImage: PlatformImage? {
        if let pendingImage { return localImage ?? PlatformImage(data: pendingImage) }
        guard case .attachment = ItemMetadata.parseIcon(value) else { return nil }
        return localImage
    }
}

// MARK: - Editor

/// Every way to change an icon: the icon as it will look on top, then a symbol or an image.
/// A popover on macOS, a full-height sheet on iOS (`pickerPresentation`).
struct ItemIconEditor: View {
    @Bindable var model: ItemIconEditorModel
    /// macOS: opens the file picker. It is owned by the presenting view, so it survives the
    /// popover closing while the open panel is in front. iOS presents it from this sheet instead,
    /// since a view cannot present the picker while its own sheet is still closing.
    let onUpload: () -> Void

    private enum Source: String, CaseIterable, Identifiable {
        case symbol = "Symbol", image = "Image"
        var id: Self { self }
    }
    @State private var source = Source.symbol
    @State private var photo: PhotosPickerItem?
    @State private var choosesPhoto = false
    #if os(iOS)
    @State private var choosesFile = false
    #endif

    var body: some View {
        VStack(spacing: Spacing.none) {
            VStack(spacing: Spacing.rowHorizontal) {
                header
                status
                Picker("Icon source", selection: $source) {
                    ForEach(Source.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(Spacing.pageMargin)
            Divider()
            switch source {
            case .symbol: symbols
            case .image: images
            }
        }
        #if os(macOS)
        .frame(width: ControlMetrics.compactSheetWidth, height: Spacing.pickerHeight)
        #else
        .frame(maxHeight: .infinity, alignment: .top)
        .fileImporter(isPresented: $choosesFile, allowedContentTypes: AttachmentIconService.supportedSourceTypes) { result in
            Task { await model.importFile(result) }
        }
        #endif
        .pasteDestination(for: IconImagePayload.self) { payloads in use(payloads.first) }
        .onAppear {
            // Open where the current icon came from.
            switch ItemMetadata.parseIcon(model.value) {
            case .attachment, .url: source = .image
            case .symbol, nil: source = model.pendingImage == nil ? .symbol : .image
            }
        }
        .onChange(of: photo) { _, chosen in
            guard let chosen else { return }
            photo = nil
            Task { await model.importPhoto { try await chosen.loadTransferable(type: IconImagePayload.self)?.data } }
        }
    }

    private func use(_ payload: IconImagePayload?) {
        guard let payload, !model.isBusy else { return }
        Task { @MainActor in await model.importData(payload.data) }
    }

    private var header: some View {
        VStack(spacing: Spacing.headerGap) {
            ItemIconPreview(value: model.value, localImage: model.localPreview, pendingImage: model.pendingImage,
                            item: model.previewItem, fallbackSymbol: model.fallbackSymbol,
                            size: ControlMetrics.iconEditorPreview)
                .dropDestination(for: IconImagePayload.self) { payloads, _ in
                    guard payloads.first != nil, !model.isBusy else { return false }
                    use(payloads.first)
                    return true
                }
            VStack(spacing: Spacing.compact) {
                Text(model.summaryTitle).font(Typography.sectionHeader).accessibilityAddTraits(.isHeader)
                if let detail = model.summaryDetail {
                    Text(detail).font(Typography.fieldLabel).secondaryText().lineLimit(1).truncationMode(.middle)
                }
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: Spacing.itemRowGap) {
                if model.canUndo {
                    Button("Undo", systemImage: "arrow.uturn.backward") { Task { await model.undo() } }
                        .accessibilityHint("Restores the previous icon")
                }
                if model.hasCustomIcon {
                    Button("Use Automatic Icon", systemImage: "arrow.counterclockwise") { Task { await model.remove() } }
                        .accessibilityHint("Goes back to the website icon or the item type icon")
                }
            }
            .buttonStyle(.bordered)
            .disabled(model.isBusy)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var status: some View {
        if model.isBusy {
            ProgressView(model.stage.label)
                .progressViewStyle(.linear)
                .font(Typography.utility)
        }
        if let error = model.error {
            InlineNotice(message: error.localizedDescription, isError: true)
        }
        if let notice = model.notice {
            InlineNotice(message: notice)
        }
    }

    // MARK: Symbols

    private var symbols: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.pageMargin) {
                TextField("Search symbols", text: $model.symbolQuery)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityLabel("Search symbols")
                let groups = model.symbolGroups
                if groups.isEmpty {
                    ContentUnavailableView("No Matching Symbols", systemImage: "magnifyingglass",
                                           description: Text("Type a full SF Symbol name to use it."))
                }
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: Spacing.headerGap) {
                        Text(group.title).font(Typography.fieldLabelProminent).secondaryText()
                            .accessibilityAddTraits(.isHeader)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: ControlMetrics.folderIconCell), spacing: Spacing.itemRowGap)],
                                  spacing: Spacing.itemRowGap) {
                            ForEach(group.names, id: \.self) { symbolButton($0) }
                        }
                    }
                }
            }
            .padding(Spacing.pageMargin)
        }
        .disabled(model.isBusy)
        #if os(iOS)
        .scrollDismissesKeyboard(.immediately)
        #endif
    }

    private func symbolButton(_ name: String) -> some View {
        let selected = model.value == "sf:" + name && model.pendingImage == nil
        let shape = RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius, style: .continuous)
        return Button { Task { await model.chooseSymbol(name) } } label: {
            Image(systemName: name)
                .font(Typography.sectionHeader)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(maxWidth: .infinity, minHeight: ControlMetrics.folderIconCell)
                .background(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: shape)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(ItemIconSymbols.spokenName(name))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Images

    private var images: some View {
        Form {
            Section {
                Button { choosesPhoto = true } label: {
                    Label("Choose from Photos", systemImage: "photo.on.rectangle").detailActionTarget()
                }
                .photosPicker(isPresented: $choosesPhoto, selection: $photo, matching: .images)
                Button {
                    #if os(iOS)
                    choosesFile = true
                    #else
                    onUpload()
                    #endif
                } label: {
                    Label("Choose File…", systemImage: "folder").detailActionTarget()
                }
                .help("Choose a PNG, JPEG, HEIC, WebP, GIF or ICO image")
                LabeledContent("Copied image") {
                    PasteButton(payloadType: IconImagePayload.self) { payloads in use(payloads.first) }
                }
            } footer: {
                #if os(macOS)
                Text("You can also drop an image on the icon.")
                #endif
            }
            Section("Web Address") {
                TextField("Icon web address", text: $model.urlText, prompt: Text(verbatim: "https://example.com/icon.png"))
                    .labelsHidden()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityLabel("Icon web address")
                    .onSubmit { Task { await model.useURL() } }
                Button { Task { await model.useURL() } } label: {
                    Label("Use This Address", systemImage: "link").detailActionTarget()
                }
                .disabled(model.urlText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .formStyle(.grouped)
        .buttonStyle(.borderless)
        .disabled(model.isBusy)
    }
}

// MARK: - The clickable icon

/// The item icon itself: click, Return or Space opens the editor; an edit badge shows on hover
/// and keyboard focus; images can be dropped or pasted on it; the context menu has
/// Change Icon… and Remove Icon. Read-only items show the icon with the reason instead.
struct ItemIconButton<Icon: View>: View {
    let model: ItemIconEditorModel
    @Binding var isPresented: Bool
    private let icon: () -> Icon
    @State private var hovering = false
    @State private var dropTargeted = false
    @State private var importing = false
    @FocusState private var focused: Bool

    init(model: ItemIconEditorModel, isPresented: Binding<Bool>, @ViewBuilder icon: @escaping () -> Icon) {
        self.model = model
        self._isPresented = isPresented
        self.icon = icon
    }

    var body: some View {
        switch model.availability {
        case .hidden:
            icon()
        case .disabled(let reason):
            icon()
                .help(reason)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Icon")
                .accessibilityValue(model.summary)
                .accessibilityHint(reason)
                .contextMenu {
                    Button("Change Icon…") {}.disabled(true)
                    Text(reason)
                }
        case .editable:
            editable
        }
    }

    private var editable: some View {
        Button { isPresented = true } label: {
            icon()
                .overlay {
                    if dropTargeted {
                        RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius)
                            .stroke(Color.accentColor, lineWidth: ControlMetrics.dropOutlineWidth)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if hovering || focused || model.isBusy {
                        Image(systemName: model.isBusy ? "arrow.up.circle.fill" : "pencil.circle.fill")
                            .font(Typography.fieldValue)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(Color.white, Color.accentColor)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($focused)
        // `.focusable()` takes key events from the button, so Return and Space are handled here.
        .onKeyPress(keys: [.return, .space]) { _ in
            isPresented = true
            return .handled
        }
        .onHover { hovering = $0 }
        .help("Change Icon")
        .accessibilityLabel("Icon")
        .accessibilityValue(model.summary)
        .accessibilityHint("Opens the icon editor. You can also drop or paste an image here.")
        .contextMenu {
            Button("Change Icon…") { isPresented = true }
            Button("Remove Icon", role: .destructive) {
                isPresented = true
                Task { await model.remove() }
            }
            .disabled(!model.hasCustomIcon)
        }
        .dropDestination(for: IconImagePayload.self) { payloads, _ in
            guard let payload = payloads.first, !model.isBusy else { return false }
            isPresented = true
            Task { await model.importData(payload.data) }
            return true
        } isTargeted: { dropTargeted = $0 }
        .pasteDestination(for: IconImagePayload.self) { payloads in
            guard let payload = payloads.first else { return }
            isPresented = true
            Task { @MainActor in await model.importData(payload.data) }
        }
        .pickerPresentation(isPresented: $isPresented, title: "Icon", closeTitle: "Done") {
            ItemIconEditor(model: model, onUpload: { importing = true })
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: AttachmentIconService.supportedSourceTypes) { result in
            isPresented = true
            Task { await model.importFile(result) }
        }
    }
}

// MARK: - Detail header

/// The detail header's icon: changes are saved at once, without opening the edit sheet.
struct ItemDetailIconControl<Icon: View>: View {
    let item: VaultItem
    let collections: [OrgCollection]
    let readOnly: Bool
    let makeEditViewModel: (VaultItem) -> ItemEditViewModel
    private let icon: () -> Icon
    @State private var model: ItemIconEditorModel?
    @State private var committer: ImmediateIconCommitter?
    @State private var presented = false

    init(item: VaultItem, collections: [OrgCollection], readOnly: Bool,
         makeEditViewModel: @escaping (VaultItem) -> ItemEditViewModel, @ViewBuilder icon: @escaping () -> Icon) {
        self.item = item
        self.collections = collections
        self.readOnly = readOnly
        self.makeEditViewModel = makeEditViewModel
        self.icon = icon
    }

    private var availability: ItemIconAvailability {
        .forItem(item, collections: collections, readOnly: readOnly, configuration: FieldIntegrations.current)
    }

    var body: some View {
        Group {
            if let model {
                ItemIconButton(model: model, isPresented: $presented, icon: icon)
            } else {
                icon()
            }
        }
        .onAppear(perform: prepare)
        .onChange(of: item.id) { _, _ in prepare() }
        .onChange(of: item.revisionDate) { _, _ in prepare() }
        .onChange(of: availability) { _, newValue in model?.update(availability: newValue) }
        .onChange(of: ItemIconCommands.shared.pending) { _, _ in handleCommand() }
    }

    private func prepare() {
        if let committer, committer.current.id == item.id {
            committer.refresh(item)
            model?.committerChanged()
            model?.update(availability: availability)
        } else {
            presented = false
            let committer = ImmediateIconCommitter(item: item, makeEditViewModel: makeEditViewModel)
            self.committer = committer
            model = ItemIconEditorModel(committer: committer, availability: availability,
                                        fallbackSymbol: item.template?.symbol ?? item.displayType.sfSymbol)
        }
        handleCommand()
    }

    /// "Change Icon…" or "Remove Icon" chosen in a menu outside the detail pane.
    private func handleCommand() {
        guard let model, let action = ItemIconCommands.shared.take(for: item.id) else { return }
        guard case .editable = model.availability else { return }
        presented = true
        if action == .remove { Task { await model.remove() } }
    }
}

// MARK: - Edit sheet

/// The edit sheet's icon: changes go into the draft and are saved with the item.
struct DraftItemIconControl: View {
    @Binding var fields: [DraftCustomField]
    @Binding var pendingIconData: Data?
    let itemID: String
    let isCreating: Bool
    let transaction: IconAttachmentTransaction
    let item: VaultItem?
    let fallbackSymbol: String
    var size: CGFloat = ControlMetrics.iconRegular
    /// Adds the icon's description and a Change Icon… button (Item Metadata section).
    var showsSummary = false
    @Environment(\.vaultReadOnly) private var readOnly
    @State private var model: ItemIconEditorModel?
    @State private var values: DraftIconCommitter.FormValues?
    @State private var presented = false

    private var availability: ItemIconAvailability {
        .forDraft(readOnly: readOnly, configuration: FieldIntegrations.current)
    }

    var body: some View {
        HStack(spacing: Spacing.itemRowGap) {
            if availability == .hidden {
                SymbolTile(symbol: fallbackSymbol, size: size)
            } else if let model {
                ItemIconButton(model: model, isPresented: $presented) { preview }
                if showsSummary {
                    // Title over detail, leading-aligned: one long phrase wrapped against the
                    // button and read as right-aligned in the form's value column.
                    VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                        Text(model.summaryTitle).font(Typography.fieldValue)
                        if let detail = model.summaryDetail {
                            Text(detail).font(Typography.fieldLabel).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    Button("Change…") { presented = true }
                        .disabled(model.availability != .editable)
                        .accessibilityLabel("Change Icon")
                }
            } else {
                preview
            }
        }
        .onAppear {
            // A row scrolled out of the form gets no `onChange`: catch up when it returns.
            values?.fields = fields
            values?.pendingIconData = pendingIconData
            model?.committerChanged()
            guard model == nil else { return }
            let values = DraftIconCommitter.FormValues(fields: fields, pendingIconData: pendingIconData)
            self.values = values
            let committer = DraftIconCommitter(values: values, fields: $fields, pendingIconData: $pendingIconData, itemID: itemID,
                                               isCreating: isCreating, transaction: transaction, item: item)
            model = ItemIconEditorModel(committer: committer, availability: availability, fallbackSymbol: fallbackSymbol)
        }
        .onChange(of: fields) {
            values?.fields = fields
            model?.committerChanged()
        }
        .onChange(of: pendingIconData) {
            values?.pendingIconData = pendingIconData
            model?.committerChanged()
        }
        .onChange(of: availability) { _, newValue in model?.update(availability: newValue) }
    }

    private var preview: some View {
        ItemIconPreview(value: ItemMetadata.storedValue(.icon, in: fields, configuration: FieldIntegrations.current),
                        localImage: model?.localPreview, pendingImage: pendingIconData, item: item,
                        fallbackSymbol: fallbackSymbol, size: size)
    }
}

// MARK: - Injection

nonisolated private struct ItemFaviconLoaderKey: EnvironmentKey {
    static var defaultValue: FaviconLoader? { nil }
}

extension EnvironmentValues {
    /// The app's icon loader, so the editor shows an item's website icon; injected by the App layer.
    var itemFaviconLoader: FaviconLoader? {
        get { self[ItemFaviconLoaderKey.self] }
        set { self[ItemFaviconLoaderKey.self] = newValue }
    }
}

#if DEBUG
#Preview("Item Icon Editor") {
    ItemIconPreview(value: "star.fill", fallbackSymbol: "key", size: 48)
}
#endif
