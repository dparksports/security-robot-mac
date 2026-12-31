cask "security-robot-mac" do
  version "2026.12.30.2"
  sha256 "17ad2c12c5a268859c8e13603939ec64573aad21a173e34e245ec8b2208f0620"

  url "https://github.com/dparksports/security-robot-mac/releases/download/v#{version}/robot-mac-gui-v#{version}-macos-arm64.zip"
  name "Security Robot for Mac"
  desc "Turn your Mac into a private security camera with Touch ID, PIN lock, and instant alerts"
  homepage "https://github.com/dparksports/security-robot-mac"

  depends_on macos: ">= :sonoma"
  depends_on arch: :arm64

  app "SecurityRobotMac.app"

  postflight do
    system_command "/usr/bin/xattr",
                   args: ["-cr", "#{appdir}/SecurityRobotMac.app"]
  end

  zap trash: [
    "~/Library/Application Support/SecurityRobotMac",
    "~/Library/LaunchAgents/com.securityrobot.menubar.plist",
    "~/.securityrobot",
  ]
end
