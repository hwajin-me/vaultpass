# homebrew-cask Specification

## Purpose
TBD - created by archiving change homebrew-cask. Update Purpose after archive.
## Requirements
### Requirement: Homebrew tap repository exists with a valid cask formula
The `hwajin-me/homebrew-tap` repository SHALL contain a cask formula at `Casks/vaultpass.rb` that installs VaultPass from the central GitHub Releases ZIP.

#### Scenario: User taps and installs VaultPass
- **WHEN** a user runs `brew tap b0x42/prizm && brew install --cask vaultpass`
- **THEN** Homebrew downloads the versioned DMG, extracts `VaultPass.app`, and places it in `/Applications`

#### Scenario: Cask formula references correct DMG URL
- **WHEN** the cask formula is evaluated
- **THEN** the `url` field resolves to `https://github.com/b0x42/prizm/releases/download/v{version}/VaultPass-v{version}.dmg`

### Requirement: Cask formula includes correct metadata
The cask formula SHALL include `name`, `desc`, `homepage`, and `sha256` fields matching the VaultPass project.

#### Scenario: Brew info displays correct metadata
- **WHEN** a user runs `brew info --cask vaultpass`
- **THEN** the output shows the app name as "VaultPass", description as "Native macOS client for Vaultwarden and self-hosted Bitwarden", and homepage as the GitHub repository URL

### Requirement: Cask enforces minimum macOS version
The cask formula SHALL declare `depends_on macos: ">= :tahoe"` to prevent installation on unsupported macOS versions.

#### Scenario: Install attempted on macOS 15
- **WHEN** a user runs `brew install --cask vaultpass` on macOS 15 (Sequoia)
- **THEN** Homebrew refuses to install with a message indicating the macOS version requirement is not met

### Requirement: Cask declares the app artifact
The cask formula SHALL declare `app "VaultPass.app"` so Homebrew moves the app to `/Applications` and manages uninstall.

#### Scenario: User uninstalls VaultPass via Homebrew
- **WHEN** a user runs `brew uninstall --cask vaultpass`
- **THEN** Homebrew removes `VaultPass.app` from `/Applications`

