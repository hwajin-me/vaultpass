import SwiftUI

/// Settings › Vault Contexts: "Work" and "Personal" groups of accounts, organizations and
/// personal vaults whose logins Safari, AutoFill and Quick Access offer first, and the site
/// rules that choose a group ("company.com → Work").
struct VaultContextsSettingsPane: View {
    @Environment(VaultContextsSettingsModel.self) private var model: VaultContextsSettingsModel?
    @Environment(AccountSwitcherModel.self) private var accounts: AccountSwitcherModel?

    var body: some View {
        if let model {
            VaultContextsForm(model: model, accounts: accounts?.accounts ?? [], activeAccountID: accounts?.activeID)
                .task { await model.reload() }
        } else {
            Form { InlineNotice(message: "Vault Contexts are unavailable in this window.", isError: true) }
                .formStyle(.grouped)
        }
    }
}

private struct VaultContextsForm: View {
    @Bindable var model: VaultContextsSettingsModel
    let accounts: [AccountSummary]
    let activeAccountID: String?

    @State private var newPattern = ""
    @State private var newRuleContextID: String?
    @State private var testSite = ""

    var body: some View {
        Form {
            Section {
                Text(Self.introduction).foregroundStyle(.secondary)
                if let error = model.errorMessage { InlineNotice(message: error, isError: true) }
            }
            ForEach(model.configuration.contexts) { context in
                VaultContextSection(model: model, context: context, accounts: accounts, activeAccountID: activeAccountID)
            }
            Section {
                Button("Add Context", systemImage: "plus") { model.addContext() }
                    .disabled(model.configuration.contexts.count >= VaultContextConfiguration.maximumContexts)
            }
            if !model.configuration.contexts.isEmpty {
                defaultSection
                rulesSection
            }
        }
        .formStyle(.grouped)
    }

    private var defaultSection: some View {
        Section {
            Picker("When no rule matches", selection: Binding(get: { model.configuration.defaultContextID },
                                                               set: { model.setDefault($0) })) {
                Text("No context").tag(String?.none)
                ForEach(model.configuration.contexts) { Text($0.name).tag(Optional($0.id)) }
            }
        } footer: {
            Text("Quick Access always uses this context, as it has no website.")
        }
    }

    private var rulesSection: some View {
        Section {
            ForEach(model.configuration.rules) { rule in
                HStack {
                    Text(rule.pattern).font(Typography.fieldValue)
                    Spacer()
                    Picker("Context for \(rule.pattern)", selection: Binding(get: { rule.contextID },
                                                                           set: { model.setContext($0, forRule: rule.id) })) {
                        ForEach(model.configuration.contexts) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Button("Remove", systemImage: "minus.circle") { model.removeRule(rule.id) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove rule for \(rule.pattern)")
                }
            }
            HStack {
                TextField("company.com or *.company.com", text: $newPattern)
                    .onSubmit(addRule)
                    .accessibilityLabel("New site rule")
                Picker("Context for the new rule", selection: Binding(
                    get: { newRuleContextID ?? model.configuration.contexts.first?.id ?? "" },
                    set: { newRuleContextID = $0 })) {
                    ForEach(model.configuration.contexts) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .fixedSize()
                Button("Add Rule", action: addRule)
                    .disabled(newPattern.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            HStack {
                TextField("Test a site", text: $testSite)
                    .accessibilityLabel("Website to test")
                if !testSite.isEmpty {
                    Text(model.contextName(forSite: testSite)).foregroundStyle(.secondary)
                        .accessibilityLabel("Context: \(model.contextName(forSite: testSite))")
                }
            }
        } header: {
            Text("Site Rules")
        } footer: {
            Text(Self.rulesFooter)
        }
    }

    private func addRule() {
        guard let contextID = newRuleContextID ?? model.configuration.contexts.first?.id else { return }
        if model.addRule(pattern: newPattern, contextID: contextID) { newPattern = "" }
    }

    static let introduction = """
        Group your accounts, organizations and personal vaults into contexts such as Work and \
        Personal. On a site that belongs to a context, Safari, AutoFill and Quick Access list that \
        context's logins first. Safari can't tell VaultPass which profile a window uses, so site rules \
        decide, and you can switch a Safari window to another context from VaultPass's toolbar button. \
        Contexts stay on this Mac.
        """
    static let rulesFooter = """
        company.com matches that site only; *.company.com matches it and every subdomain. The most \
        specific rule wins. Rules for a whole public domain such as *.com or *.co.uk are not allowed.
        """
}

private struct VaultContextSection: View {
    let model: VaultContextsSettingsModel
    let context: VaultContext
    let accounts: [AccountSummary]
    let activeAccountID: String?

    @State private var name = ""
    @State private var confirmingDelete = false

    var body: some View {
        Section {
            HStack {
                TextField("Name", text: $name)
                    .onSubmit { model.rename(context.id, to: name) }
                    .accessibilityLabel("Context name")
                if name != context.name {
                    Button("Rename") { model.rename(context.id, to: name) }
                }
            }
            Picker("Symbol", selection: Binding(get: { context.symbol }, set: { model.setSymbol($0, for: context.id) })) {
                ForEach(VaultContext.symbols, id: \.self) { Label($0, systemImage: $0).labelStyle(.iconOnly).tag($0) }
            }
            ForEach(accounts) { account in sources(for: account) }
            ForEach(signedOutSources, id: \.self) { source in
                Toggle("Signed-out account", isOn: Binding(get: { true },
                                                            set: { if !$0 { model.setSource(source, included: false, in: context.id) } }))
                    .help("This account is no longer signed in on this Mac. Turn off to remove it.")
            }
            Toggle("Show only this context's logins", isOn: Binding(get: { context.onlyThisContext },
                                                                   set: { model.setOnlyThisContext($0, for: context.id) }))
            Button("Delete Context…", role: .destructive) { confirmingDelete = true }
                .buttonStyle(.borderless)
        } header: {
            Label(context.name, systemImage: context.symbol)
        }
        .onAppear { name = context.name }
        .onChange(of: context.name) { _, saved in name = saved }
        .confirmationDialog("Delete “\(context.name)”?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { model.deleteContext(context.id) }
        } message: {
            Text("Its site rules are deleted too. Your vault items are not changed.")
        }
    }

    @ViewBuilder
    private func sources(for account: AccountSummary) -> some View {
        toggle(account.emailAndServer, source: .account(id: account.id))
        if !context.sources.contains(.account(id: account.id)) {
            toggle("\(account.displayName): Personal vault", source: .personalVault(accountID: account.id))
            if account.id == activeAccountID {
                ForEach(model.organizations) { organization in
                    toggle("\(account.displayName): \(organization.name)",
                           source: .organization(accountID: account.id, organizationID: organization.id))
                }
            }
            ForEach(otherOrganizationSources(of: account), id: \.self) { source in
                toggle("\(account.displayName): an organization (unlock this account to see its name)", source: source)
            }
        }
    }

    private func toggle(_ title: String, source: VaultSource) -> some View {
        Toggle(title, isOn: Binding(get: { context.sources.contains(source) },
                                    set: { model.setSource(source, included: $0, in: context.id) }))
    }

    /// Organization sources of an account whose organizations are not loaded (not active).
    private func otherOrganizationSources(of account: AccountSummary) -> [VaultSource] {
        guard account.id != activeAccountID else { return [] }
        return context.sources.filter {
            if case .organization(let id, _) = $0 { return id == account.id }
            return false
        }
    }

    private var signedOutSources: [VaultSource] {
        let ids = Set(accounts.map(\.id))
        return context.sources.filter { !ids.contains($0.accountID) }
    }
}

#if DEBUG
#Preview("Vaultcontexts", traits: .fixedLayout(width: 880, height: 680)) {
    CanvasPreview { data in
        data.settings(.vaultContexts)
    }
}
#endif
