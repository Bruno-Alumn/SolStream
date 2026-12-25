# Homebrew cask for SolStream's Mac app. It lives in the tap repository
# Bruno-Alumn/homebrew-solstream (Casks/solstream.rb); this copy is the source.
# scripts/update-packages.sh sets the version and sha256 from the latest release.
cask "solstream" do
  version "2.2.2"
  sha256 "dd87de5274b9ef22abbd494f83d401fea1c21114b69ace5c2611b955181abf58"

  url "https://github.com/Bruno-Alumn/SolStream/releases/download/v#{version}/SolStream-#{version}-macOS.zip"
  name "SolStream"
  desc "Stream Windows apps from a PC, each in its own native window"
  homepage "https://github.com/Bruno-Alumn/SolStream"

  livecheck do
    url :url
    strategy :github_latest
  end

  # The app updates itself from GitHub releases.
  auto_updates true
  depends_on macos: :sonoma

  app "SolStream.app"

  uninstall quit: "com.solstream.macclient"

  zap trash: [
    "~/Applications/SolStream Apps",
    "~/Library/Application Support/SolStream",
    "~/Library/Caches/com.solstream.macclient",
    "~/Library/HTTPStorages/com.solstream.macclient",
    "~/Library/Logs/SolStream",
    "~/Library/Preferences/com.solstream.macclient.plist",
    "~/Library/Saved Application State/com.solstream.macclient.savedState",
  ]

  caveats <<~EOS
    The PC needs SolStream too: run SolStreamSetup from
    https://github.com/Bruno-Alumn/SolStream/releases/latest on Windows.
  EOS
end
