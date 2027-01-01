cask "security-robot-mac" do
  version "2027.01.01"
  sha256 "4455069aa63ee83e76525d10e4fb89ebccfd65d534acff32dc3097fdb7ad4929"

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
