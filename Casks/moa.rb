cask "moa" do
  arch arm: "arm64", intel: "x86_64"

  version "1.10.1"
  sha256 arm:   "7af7a58a42b962f82ac897380867e3f3651b630966571b3d2edf41624293a4a3",
         intel: "bcebf1e320e62471c8f26c3585ac308f0a86bf1c8fbcda0f4916017fd09a055f"

  url "https://github.com/MoarLiu/Moa/releases/download/v#{version}/Moa-#{version}-macos-#{arch}.dmg"
  name "Moa"
  desc "Local macOS menu bar control plane for multi-AI-agent accounts, providers, and usage"
  homepage "https://github.com/MoarLiu/Moa"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :monterey"

  app "Moa.app"
  binary "#{appdir}/Moa.app/Contents/MacOS/Moa", target: "moa"

  zap trash: [
    "~/Library/Application Support/Moa",
    "~/Library/Preferences/com.moarliu.moa.plist",
  ]
end
