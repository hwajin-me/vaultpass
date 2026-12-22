cask "vaultpass" do
  version "1.0.10"
  sha256 "08a26910cac3e1e8500d64f801f360781a51a21bddebc5820aa45c89a0c610b4"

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
