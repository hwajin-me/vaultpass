# VaultPass distribution

### Requirement: Mac downloads

#### Scenario: A user downloads the current release
- **WHEN** a release is published
- **THEN** its versioned ZIP contains the signed, hardened and notarized Mac app, its icon and both signed extensions.
- **AND** the Homebrew cask and update feed identify the same version and SHA-256 digest.

### Requirement: Store distribution

#### Scenario: A build reaches TestFlight
- **WHEN** the release owner verifies a distribution
- **THEN** the version, build, platform, processing state and tester eligibility are checked separately. Store builds exclude the Mac direct updater.

### Requirement: Continuous integration

#### Scenario: A pull request targets main
- **WHEN** the CI workflow runs
- **THEN** it checks scripts and exercises the Mac scheme. Mobile verification is recorded separately.
