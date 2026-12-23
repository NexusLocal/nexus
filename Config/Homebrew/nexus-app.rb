cask "nexus-app" do
  version "0.0.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/NexusLocal/nexus/releases/download/v#{version}/Nexus.dmg"
  name "Nexus"
  desc "Local development environment for PHP, Laravel, WordPress and Node.js"
  homepage "https://github.com/NexusLocal/nexus"

  livecheck do
    url "https://github.com/NexusLocal/nexus/releases/latest/download/appcast.xml"
    strategy :sparkle, &:short_version
  end

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :golden_gate

  app "Nexus.app"

  # Homebrew runs this script also at an upgrade. The script removes something only at an uninstall.
  uninstall quit:   "nl.roodfruit.nexus",
            script: {
              executable: "#{appdir}/Nexus.app/Contents/Helpers/nexus",
              args:       ["homebrew-uninstall"],
            }

  # The databases of the user stay in ~/Library/Application Support/Nexus, as after nexus uninstall.
  zap trash: [
    "~/Library/Caches/nl.roodfruit.nexus",
    "~/Library/Caches/nl.roodfruit.nexus.cli",
    "~/Library/Caches/nl.roodfruit.nexus.daemon",
    "~/Library/HTTPStorages/nl.roodfruit.nexus",
    "~/Library/HTTPStorages/nl.roodfruit.nexus.binarycookies",
    "~/Library/HTTPStorages/nl.roodfruit.nexus.cli",
    "~/Library/HTTPStorages/nl.roodfruit.nexus.daemon",
    "~/Library/HTTPStorages/nl.roodfruit.nexus.daemon.binarycookies",
    "~/Library/Preferences/nl.roodfruit.nexus.plist",
  ]
end
