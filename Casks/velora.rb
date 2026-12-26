cask "velora" do
  version "2.0.2"
  sha256 "d90000b01913f3607a58472546e036a2a7f500ee9a4a628b9103a3ff0fcc6276"

  url "https://github.com/0x5446/velora/releases/download/v#{version}/Velora-#{version}-arm64.dmg",
      verified: "github.com/0x5446/velora/"
  name "Velora"
  desc "100% on-device voice dictation, polishing, and translation for Apple Silicon"
  homepage "https://velora.novabox.ai"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates false
  depends_on macos: ">= :sonoma"
  depends_on arch: :arm64

  app "Velora.app"

  zap trash: [
    "~/Library/Application Support/Velora",
    "~/Library/Preferences/app.velora.mac.plist",
  ]
end
