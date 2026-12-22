## ADDED Requirements

### Requirement: Installation and product documentation

The README SHALL describe Mac, iPhone and iPad availability, server requirements, account setup, privacy and the supported distribution channels.

#### Scenario: A user wants to install VaultPass
- **WHEN** a user opens the README
- **THEN** they can find the signed Mac download, Homebrew installation and invitation-based TestFlight access without local compilation instructions.

### Requirement: Contributor documentation

#### Scenario: A contributor reviews the project
- **WHEN** a contributor opens DEVELOPMENT.md
- **THEN** they find the platform boundaries, test scope and distribution checks.

### Requirement: SECURITY.md exists and documents the threat model
The repository SHALL contain a `SECURITY.md` at the root satisfying CONSTITUTION §VII
(Radical Transparency).

#### Scenario: User audits encryption approach
- **WHEN** a technically literate user reads `SECURITY.md`
- **THEN** they can independently verify what data is encrypted, which algorithm is used (with inline spec references: RFC 9106 for Argon2id, Bitwarden Security Whitepaper for EncString), and where keys are stored

#### Scenario: User reads what the app does not protect against
- **WHEN** a user reads `SECURITY.md`
- **THEN** they find an explicit list of out-of-scope threats (e.g. physical access, malicious apps with full disk access, compromised self-hosted server)

#### Scenario: User wants to report a vulnerability
- **WHEN** a user reads `SECURITY.md`
- **THEN** they find a clear instruction to report via GitHub Security Advisories (private disclosure) on the repository

### Requirement: About window shows app identity and acknowledgements
The app SHALL show a custom SwiftUI About window (replacing the default macOS About panel)
containing: app name, version, tagline, clickable GitHub repository link, "Built with"
section (Swift 6.2, open source, auditable), and acknowledgements (Vaultwarden/Bitwarden
API, Argon2Swift). No copyright line. Accessible via VaultPass → About VaultPass menu item.

#### Scenario: User opens About VaultPass
- **WHEN** a user selects VaultPass → About VaultPass from the menu bar
- **THEN** a window appears showing the app name, current version, tagline ("Your secrets. Your server. Our user interface."), a clickable link to the GitHub repository, the "Built with" section, and acknowledgements

#### Scenario: User clicks the GitHub link
- **WHEN** a user clicks the GitHub repository link in the About window
- **THEN** the link opens in the default browser

#### Scenario: Version reflects the current build
- **WHEN** the About window is shown
- **THEN** the version number matches the value in `Info.plist` (CFBundleShortVersionString + CFBundleVersion)

### Requirement: Repository identity

#### Scenario: A user follows a product link
- **WHEN** a user follows a VaultPass download or contribution link
- **THEN** it points to `hwajin-me/vaultpass`. The credits retain the original project attribution.

### Requirement: Community resources

#### Scenario: A contributor proposes a change
- **WHEN** a contributor opens the contribution guide
- **THEN** it directs them to the pull request process, code of conduct and private security reporting channel.

### Requirement: Social preview image exists
The repository SHALL have a social preview image (`assets/social-preview.png`, 1280×640px)
set in GitHub Settings → Social preview, so the repo looks professional when shared on
social media or messaging apps.

#### Scenario: Repo link is shared
- **WHEN** a user shares the GitHub URL in Slack, Twitter, or iMessage
- **THEN** the preview card shows the VaultPass icon, name, and tagline — not a blank or generic GitHub card

### Requirement: Branch protection on main
The `main` branch SHALL be protected: direct pushes are disallowed, CI must pass before
merge, and at least one review is required. Configured in GitHub Settings → Branches.

#### Scenario: Contributor pushes directly to main
- **WHEN** anyone attempts to push directly to `main`
- **THEN** GitHub rejects the push and instructs them to open a pull request

### Requirement: Product screenshots

#### Scenario: A user compares platforms
- **WHEN** a user reads the README
- **THEN** they see current Mac, iPhone and iPad captures from a fictional vault, with descriptive alternative text. The social preview uses the current product identity.

### Requirement: Signing configuration

#### Scenario: A contributor reviews tracked project files
- **WHEN** the signing template is inspected
- **THEN** it contains no personal signing identity or credentials.
