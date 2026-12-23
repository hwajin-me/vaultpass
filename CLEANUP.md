# Repository maintenance

Use the [architecture guide](DEVELOPMENT.md) for current source and test locations. The original directory migration is historical.

- Keep the current app icon, product screenshots and social preview in [assets](assets/). Keep feature-specific captures beside their specifications.
- Keep generated archives, signing files, simulator state and raw logs out of commits.
- Verify local links after moving guides. Preserve dated test reports and archived proposals as historical records.
- Compare the published ZIP checksum against both the [update feed](update.json) and [central Homebrew cask](https://github.com/hwajin-me/homebrew-tap/blob/main/Casks/vaultpass.rb) after a Mac release.
