import SwiftUI

// MARK: - ItemEditView

/// Modal sheet container for editing a vault item.
///
/// The header names the item being edited (and scrolls with the form on iOS); the form
/// scrolls below it, and Cancel and Save sit in the sheet's toolbar so they stay in view on a
/// long form. Sheet presentation is managed by the caller (`ItemDetailView`,
/// `VaultBrowserView`), which toggles `isPresented` from `viewModel.isDismissed`.
///
/// Keyboard shortcuts:
/// - Return: Save (the toolbar's default button); ⌘S: Save, from the File menu
/// - Esc / ⌘.: Cancel, which asks before discarding changes (spec §8.3)
struct ItemEditView: View {

    @ObservedObject var viewModel: ItemEditViewModel

    /// Drives sheet dismissal from the parent.
    @Binding var isPresented: Bool

    /// Called when the user confirms deletion from the edit sheet.
    var onDelete: ((String) async -> Void)? = nil

    /// Whether the discard confirmation alert is currently showing.
    @State private var showingDiscardAlert = false
    /// Whether the delete confirmation alert is currently showing.
    @State private var showingDeleteAlert = false

    @FocusState private var nameFocused: Bool
    @Environment(\.vaultReadOnly) private var readOnly

    /// The size the user last left the sheet at, so the next editor opens the same way.
    @Preference("itemEditorWidth") private var savedWidth: Double = 0
    @Preference("itemEditorHeight") private var savedHeight: Double = 0
    /// Tracked outside SwiftUI state: a resize must not redraw the form on every frame. It is
    /// written to the defaults once, when the sheet closes.
    @State private var liveSize = LiveSize()

    var body: some View {
        VStack(spacing: Spacing.none) {
            notices
            #if !os(iOS)
            header
                .disabled(readOnly)
                .padding(.bottom, Spacing.pageHeaderBottom)
            // The header stays put while the form scrolls: the line says where the form begins,
            // so a card scrolled under it reads as scrolled, not as an empty field.
            Divider()
            #endif
            Form {
            #if os(iOS)
            Section {
                header
                    .disabled(readOnly)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            #endif
            if !viewModel.isEditing && (!viewModel.organizations.isEmpty || viewModel.ownershipRefusal != nil) {
                ownerSection
            } else if viewModel.isEditing && !viewModel.organizations.isEmpty {
                currentOwnerSection
            }
            // Collection picker — shown for org items (replaces folder picker).
            // Folder picker — shown for personal items when folders exist.
            if viewModel.draft.organizationId != nil {
                // Org item: collection picker
                let orgCollections = viewModel.collections.filter {
                    $0.organizationId == viewModel.draft.organizationId
                }
                if !orgCollections.isEmpty {
                    Section("Collections") {
                        ForEach(orgCollections) { collection in
                            Toggle(collection.name, isOn: Binding(
                                get: { viewModel.draft.collectionIds.contains(collection.id) },
                                set: { selected in
                                    viewModel.draft.collectionIds.removeAll { $0 == collection.id }
                                    if selected { viewModel.draft.collectionIds.append(collection.id) }
                                }
                            ))
                        }
                    }
                }
            } else if !viewModel.folders.isEmpty {
                Section {
                    Picker("Folder", selection: $viewModel.draft.folderId) {
                        Text("None").tag(String?.none)
                        ForEach(viewModel.folders) { folder in
                            Text(folder.name).tag(Optional(folder.id))
                        }
                    }
                    .pickerStyle(.menu)
                } header: {
                    #if os(macOS)
                    Text("Folder")
                    #endif
                }
            }

            // Per-type edit form.
            if viewModel.creatingCertificate {
                CertificateImport(draft: $viewModel.draft)
            } else {
                typeEditForm
                ItemMetadataEditSection(fields: $viewModel.draft.metadataFields,
                                        items: viewModel.metadataItems, itemID: viewModel.draft.id,
                                        pendingIconData: $viewModel.pendingIconData, isCreating: !viewModel.isEditing,
                                        showsSignIn: !isLogin)
            }


            // Delete button — shown only when editing an existing item (not during creation).
            if viewModel.isEditing, onDelete != nil {
                Section {
                    Button("Move to Trash…", role: .destructive) {
                        showingDeleteAlert = true
                    }
                    .accessibilityIdentifier(AccessibilityID.Edit.deleteButton)
                    .vaultMutationControl()
                }
            }
            }.formStyle(.grouped)
            #if os(macOS)
            // The scroller sat between the cards and the sheet's edge, always visible with a
            // mouse; the form still scrolls with the wheel, trackpad and keyboard.
            .scrollIndicators(.hidden)
            #endif
            #if os(iOS)
            .scrollDismissesKeyboard(.immediately)
            .environment(\.font, Typography.fieldValue)
            #endif
            // A grouped macOS form right-aligns field text against the label; values read and
            // scan better starting at one leading edge, like the detail pane.
            .multilineTextAlignment(.leading)
            // Read-only freezes the form and Save; Cancel stays enabled.
            .disabled(readOnly)
        }
        #if os(macOS)
        .frame(minWidth: ControlMetrics.itemEditorMinWidth,
               idealWidth: EditorSheetSize.ideal(saved: savedWidth, minimum: ControlMetrics.itemEditorMinWidth,
                                                 fallback: ControlMetrics.itemEditorIdealWidth),
               maxWidth: .infinity,
               minHeight: ControlMetrics.itemEditorMinHeight,
               idealHeight: EditorSheetSize.ideal(saved: savedHeight, minimum: ControlMetrics.itemEditorMinHeight,
                                                  fallback: ControlMetrics.itemEditorIdealHeight),
               maxHeight: .infinity)
        #endif
        .onGeometryChange(for: CGSize.self) { $0.size } action: { liveSize.value = $0 }
        .toolbar { actions }
        .overlay(alignment: .top) {
            if viewModel.isSaving {
                ProgressView(viewModel.isEditing ? "Saving changes…" : "Creating item…")
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                    .padding()
                    .accessibilityIdentifier("vault.saveProgress")
            }
        }
        #if os(iOS)
        .background(Color.platformWindowBackground)
        // A swipe would close the sheet without asking; Cancel asks first.
        .interactiveDismissDisabled(viewModel.hasChanges || viewModel.isSaving)
        .navigationTitle(viewModel.isEditing ? "Edit Item" : "New Item")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            if EditorInitialFocus.target(isCreating: !viewModel.isEditing, name: viewModel.draft.name) == .name {
                nameFocused = true
            }
        }
        // Esc and ⌘. (cancelOperation) invoke the same discard logic as Cancel (spec §8.3).
        .onExitCommand {
            handleDiscard()
        }
        // Discard confirmation alert (spec §8.3).
        .alert("Discard Changes?", isPresented: $showingDiscardAlert) {
            Button("Discard Changes", role: .destructive) {
                viewModel.discard()
            }
            Button("Keep Editing", role: .cancel) { }
        } message: {
            Text("Your unsaved changes will be lost.")
        }
        // Delete confirmation alert — dismiss sheet then execute soft-delete.
        .alert("Move to Trash?", isPresented: $showingDeleteAlert) {
            Button("Move to Trash", role: .destructive) {
                let itemId = viewModel.draft.id
                viewModel.discard()
                if let onDelete {
                    Task { await onDelete(itemId) }
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("\"\(viewModel.draft.name)\" will be moved to Trash.")
        }
        // Dismiss the sheet when the ViewModel signals it (save success or discard).
        .disabled(viewModel.isSaving)
        .environmentObject(viewModel.iconTransaction)
        .alert("Item saved", isPresented: Binding(
            get: { viewModel.savedNotice != nil && !viewModel.isDismissed },
            set: { if !$0 { viewModel.acknowledgeSavedNotice() } }
        )) {
            Button("OK") { viewModel.acknowledgeSavedNotice() }
        } message: { Text(viewModel.savedNotice ?? "") }
        .onDisappear {
            rememberSize()
            viewModel.discard()
        }
        .onChange(of: viewModel.isDismissed) { _, dismissed in
            if dismissed { isPresented = false }
        }
        // The form is disabled while saving and errors appear above it, out of VoiceOver's
        // focus: announce both so a save that is slow or fails is not silent.
        .onChange(of: viewModel.isSaving) { _, saving in
            if saving { AccessibilityNotification.Announcement("Saving").post() }
        }
        .onChange(of: viewModel.saveError) { _, error in
            if let error { AccessibilityNotification.Announcement("Could not save. \(error)").post() }
        }
    }

    // MARK: - Owner

    /// Where a new item is saved. With "Remove individual vault" in force My Vault is not
    /// offered and the reason is shown, instead of a Save that fails.
    @ViewBuilder
    private var ownerSection: some View {
        Section {
            Picker("Owner", selection: Binding(get: { viewModel.draft.organizationId },
                                               set: { viewModel.setOwner($0) })) {
                if viewModel.allowsPersonalOwnership || viewModel.draft.organizationId == nil {
                    Text("My Vault").tag(String?.none)
                }
                ForEach(viewModel.organizations) { organization in
                    Text(organization.name).tag(Optional(organization.id))
                }
            }
            .pickerStyle(.menu)
            if let refusal = viewModel.ownershipRefusal {
                InlineNotice(message: refusal, isError: true)
            } else if !viewModel.allowsPersonalOwnership {
                Text(viewModel.policies.attributed("New items must be saved to an organization.", .personalOwnership))
                    .font(Typography.utility)
                    .secondaryText()
            }
        }
    }

    /// An existing item's owner, read-only: the editor saves changes in place and never moves
    /// an item. Moving a personal item is its own action (it re-encrypts the item and cannot be
    /// undone), so the hint names it.
    @ViewBuilder
    private var currentOwnerSection: some View {
        Section {
            LabeledContent("Owner", value: ownerName)
            if viewModel.draft.organizationId == nil {
                Text("Use Move to Organization… to change it.")
                    .font(Typography.utility)
                    .secondaryText()
            }
        }
    }

    private var isLogin: Bool {
        if case .login = viewModel.draft.content { return true }
        return false
    }

    private var ownerName: String {
        guard let organizationId = viewModel.draft.organizationId else { return "My Vault" }
        return viewModel.organizations.first { $0.id == organizationId }?.name ?? "Organization"
    }

    // MARK: - Header

    /// The item being edited, named the way the detail pane names it: icon, the name as the
    /// page title (edited in place), and the type underneath. It stays put while the form
    /// scrolls, so a long form never loses which item it belongs to.
    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            HStack(alignment: .center, spacing: Spacing.itemRowGap) {
                DraftItemIconControl(fields: $viewModel.draft.metadataFields,
                                     pendingIconData: $viewModel.pendingIconData,
                                     itemID: viewModel.draft.id, isCreating: !viewModel.isEditing,
                                     transaction: viewModel.iconTransaction,
                                     item: viewModel.metadataItems.first { $0.id == viewModel.draft.id },
                                     fallbackSymbol: editorSymbol)
                    .disabled(viewModel.creatingCertificate)
                VStack(alignment: .leading, spacing: Spacing.compact) {
                    TextField(text: $viewModel.draft.name, prompt: Text("Name")) { Text("Name") }
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .font(Typography.pageTitle)
                        .focused($nameFocused)
                        .accessibilityLabel("Name")
                    Text(typeName)
                        .font(Typography.fieldLabel)
                        .secondaryText()
                        .accessibilityLabel("Type: \(typeName)")
                }
                #if os(iOS)
                .editorFocusArea($nameFocused)
                #endif
                #if os(macOS)
                Spacer(minLength: Spacing.headerGap)
                #endif
                Toggle(isOn: $viewModel.draft.isFavorite) {
                    Label("Favorite", systemImage: viewModel.draft.isFavorite ? "star.fill" : "star")
                }
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(viewModel.draft.isFavorite ? Color.yellow : Color.secondary)
                .help(viewModel.draft.isFavorite ? "Remove from Favorites" : "Add to Favorites")
                .accessibilityLabel("Favorite")
            }
            if let error = viewModel.nameValidationError {
                InlineNotice(message: error, isError: true)
            }
        }
        .padding(.horizontal, Spacing.pageMargin)
        .padding(.top, Spacing.pageHeaderBottom)
    }

    /// "Login", or the document template's name ("Passport") for template items.
    private var typeName: String {
        if let template = ItemTemplate.parse(viewModel.draft.metadataFields.map(\.customField)) {
            return template.title
        }
        return itemType.displayName
    }

    private var itemType: ItemType {
        switch viewModel.draft.content {
        case .login: .login
        case .card: .card
        case .identity: .identity
        case .secureNote: .secureNote
        case .sshKey: .sshKey
        }
    }

    // MARK: - Actions

    /// In the sheet's toolbar (macOS draws these along the sheet's bottom edge, outside the
    /// scrolling form), so Save never scrolls out of reach. Save is the prominent glass button:
    /// the one action the sheet exists for.
    @ToolbarContentBuilder
    private var actions: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel", action: handleDiscard)
                .keyboardShortcut(.cancelAction)
                .help("Close without saving (Esc)")
                .accessibilityIdentifier(AccessibilityID.Edit.discardButton)
        }
        ToolbarItem(placement: .confirmationAction) {
            HStack(spacing: Spacing.headerGap) {
                if viewModel.isSaving {
                    // The button title already says "Saving…"; VoiceOver hears it there.
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                }
                Button(viewModel.isSaving ? "Saving…" : "Save", action: viewModel.save)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!viewModel.canSave || readOnly)
                    .help("Save (⌘S)")
                    .accessibilityIdentifier(AccessibilityID.Edit.saveButton)
            }
        }
    }

    private func rememberSize() {
        let size = liveSize.value
        guard size.width > 0, size.height > 0 else { return }
        savedWidth = Double(size.width)
        savedHeight = Double(size.height)
    }

    /// Save failures stay on screen until the next attempt; the draft is never cleared on error.
    /// Only a revision conflict offers Sync, inside its own notice.
    @ViewBuilder
    private var notices: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            if let notice = viewModel.draftNotice {
                InlineNotice(message: notice)
            }
            if viewModel.showsConflict {
                HStack(spacing: Spacing.headerGap) {
                    InlineNotice(message: "This item changed in another app or device. Sync to get the latest version; your changes here are kept until you close the editor.", isError: true)
                    Spacer(minLength: Spacing.headerGap)
                    if let sync = viewModel.onRequestSync {
                        Button("Sync Vault") { sync() }
                    }
                }
                .accessibilityElement(children: .contain)
            } else if let error = viewModel.saveError {
                InlineNotice(message: error, isError: true)
                    .accessibilityIdentifier(AccessibilityID.Edit.errorBanner)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.pageMargin)
        .padding(.top, viewModel.draftNotice == nil && !viewModel.showsConflict && viewModel.saveError == nil ? Spacing.none : Spacing.rowVertical)
    }

    private var editorSymbol: String {
        if let template = ItemTemplate.parse(viewModel.draft.metadataFields.map {
            CustomField(name: $0.name, value: $0.value, type: $0.type, linkedId: $0.linkedId)
        }) { return template.symbol }
        // Several statements: the switch needs an explicit `return` (no implicit return here).
        return switch viewModel.draft.content {
        case .login: ItemType.login.sfSymbol
        case .card: ItemType.card.sfSymbol
        case .identity: ItemType.identity.sfSymbol
        case .secureNote: ItemType.secureNote.sfSymbol
        case .sshKey: ItemType.sshKey.sfSymbol
        }
    }

    // MARK: - Per-type dispatch

    @ViewBuilder
    private var typeEditForm: some View {
        if let error = viewModel.metadataValidationError {
            InlineNotice(message: error, isError: true)
        }
        // The setup key's own error shows under the key in the login form, where it is fixed.
        switch viewModel.draft.content {
        case .login(let content):
            // Use a local binding projected from the draft's associated value.
            LoginEditForm(draft: Binding(
                get:  {
                    guard case .login(let c) = viewModel.draft.content else { return content }
                    return c
                },
                set:  { newContent in viewModel.draft.content = .login(newContent) }
            ), name: $viewModel.draft.name, isCreating: !viewModel.isEditing,
                          items: viewModel.metadataItems, itemID: viewModel.draft.id)

        case .card(let content):
            CardEditForm(draft: Binding(
                get:  {
                    guard case .card(let c) = viewModel.draft.content else { return content }
                    return c
                },
                set:  { newContent in viewModel.draft.content = .card(newContent) }
            ))

        case .identity(let content):
            IdentityEditForm(draft: Binding(
                get:  {
                    guard case .identity(let c) = viewModel.draft.content else { return content }
                    return c
                },
                set:  { newContent in viewModel.draft.content = .identity(newContent) }
            ))

        case .secureNote(let content):
            SecureNoteEditForm(draft: Binding(
                get:  {
                    guard case .secureNote(let c) = viewModel.draft.content else { return content }
                    return c
                },
                set:  { newContent in viewModel.draft.content = .secureNote(newContent) }
            ))

        case .sshKey(let content):
            SSHKeyEditForm(draft: Binding(
                get:  {
                    guard case .sshKey(let c) = viewModel.draft.content else { return content }
                    return c
                },
                set:  { newContent in viewModel.draft.content = .sshKey(newContent) }
            ))
        }
    }

    // MARK: - Discard logic

    /// Handles both the Discard button press and the Esc key.
    ///
    /// - If no changes have been made: dismiss immediately without a prompt (spec §8.3 "no changes" scenario).
    /// - If unsaved changes exist: show the confirmation alert first (spec §8.3 "with changes" scenario).
    private func handleDiscard() {
        if viewModel.hasChanges {
            showingDiscardAlert = true
        } else {
            viewModel.discard()
        }
    }
}

// MARK: - Sizing and focus rules

/// Reference box for the live sheet size: mutated on every resize frame without invalidating
/// the view (it is not observable), read once when the sheet closes.
final class LiveSize {
    var value: CGSize = .zero
}

/// The editor's opening size: the size the user last chose, never below the minimum.
nonisolated enum EditorSheetSize {
    /// Larger stored values are treated as damaged rather than opening an off-screen sheet.
    static let largestRemembered: Double = 10_000

    static func ideal(saved: Double, minimum: CGFloat, fallback: CGFloat) -> CGFloat {
        guard saved.isFinite, saved > 0, saved <= largestRemembered else { return fallback }
        return max(minimum, CGFloat(saved))
    }
}

/// Where the keyboard starts when the editor opens.
nonisolated enum EditorInitialFocus: Equatable {
    case name
    /// Nothing focused: Tab starts at the top, and Return saves an unchanged item at once.
    case none

    /// A new item starts at its name; an existing one only when its name (the one required
    /// field) is empty. Focusing a filled name would select it, one keystroke from replacing it.
    static func target(isCreating: Bool, name: String) -> EditorInitialFocus {
        isCreating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .name : .none
    }
}

#if DEBUG
#Preview("Login", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[0]), isPresented: .constant(true))
    }
}

#Preview("Card", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[2]), isPresented: .constant(true))
    }
}

#Preview("Identity", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[3]), isPresented: .constant(true))
    }
}

#Preview("SecureNote", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[4]), isPresented: .constant(true))
    }
}

#Preview("SSHKey", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[5]), isPresented: .constant(true))
    }
}
#endif
