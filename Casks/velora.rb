cask "velora" do
  version "2.0.1"
  sha256 "2809d9e85c4f8ae1f67d1166446d08157bd70ed89ff0b0cbe37be5d0b6bd7ccf"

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
