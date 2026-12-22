cask "vaultpass" do
  version "1.0.6"
  sha256 "2320325a7d71c88b7c4f351a7c71b6c947ebe48e9a568e4c90c6db50631be174"

  url "https://github.com/hwajin-me/vaultpass/releases/download/v#{version}/VaultPass-#{version}.zip"
  name "VaultPass"
  desc "Native client for Vaultwarden and self-hosted Bitwarden"
  homepage "https://github.com/hwajin-me/vaultpass"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "VaultPass.app"

  uninstall quit: "us.myong.vaultpass"

  zap trash: [
    "~/Library/Application Scripts/us.myong.vaultpass",
    "~/Library/Application Scripts/us.myong.vaultpass.credential-provider",
    "~/Library/Application Scripts/us.myong.vaultpass.safari",
    "~/Library/Containers/us.myong.vaultpass",
    "~/Library/Containers/us.myong.vaultpass.credential-provider",
    "~/Library/Containers/us.myong.vaultpass.safari",
    "~/Library/Group Containers/group.us.myong.vaultpass",
  ]
end
