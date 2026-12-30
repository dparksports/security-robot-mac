import Foundation
import os

/// Installs or upgrades the bundled `SecurityRobotMenuBar` helper into
/// `~/Applications/SecurityRobotMenuBar` whenever `SecurityRobotMac.app`
/// launches with a newer (or different) version.
enum MenuBarInstaller {
    private static let label = "com.securityrobot.menubar"

    static func syncIfNeeded() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        guard let helperURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/SecurityRobotMenuBar") as URL?,
              fm.fileExists(atPath: helperURL.path) else {
            return
        }

        let bundledVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
        let supportDir = home + "/Library/Application Support/SecurityRobotMac"
        let versionFile = supportDir + "/menubar_version.txt"
        let destDir = home + "/Applications"
        let destPath = destDir + "/SecurityRobotMenuBar"
        let plistPath = home + "/Library/LaunchAgents/\(label).plist"

        let installedVersion = (try? String(contentsOfFile: versionFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Already up to date and binary is present on disk.
        if installedVersion == bundledVersion, fm.fileExists(atPath: destPath), fm.fileExists(atPath: plistPath) {
            return
        }

        // Preserve any existing SECURITY_ROBOT_ROOT / WorkingDirectory from the prior plist.
        var existingRoot: String? = nil
        if let data = fm.contents(atPath: plistPath),
           let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
            if let env = dict["EnvironmentVariables"] as? [String: String],
               let r = env["SECURITY_ROBOT_ROOT"], !r.isEmpty {
                existingRoot = r
            } else if let wd = dict["WorkingDirectory"] as? String, !wd.isEmpty {
                existingRoot = wd
            }
        }

        DispatchQueue.global(qos: .utility).async {
            let uid = String(getuid())
            // Stop previous version cleanly before replacing the binary.
            _ = run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
            Thread.sleep(forTimeInterval: 1.0)

            do {
                try fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)
                try fm.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
                try fm.createDirectory(atPath: home + "/Library/LaunchAgents", withIntermediateDirectories: true)

                let tmpPath = destPath + ".new"
                if fm.fileExists(atPath: tmpPath) { try? fm.removeItem(atPath: tmpPath) }
                try fm.copyItem(atPath: helperURL.path, toPath: tmpPath)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpPath)
                if fm.fileExists(atPath: destPath) { try fm.removeItem(atPath: destPath) }
                try fm.moveItem(atPath: tmpPath, toPath: destPath)

                var plist: [String: Any] = [
                    "Label": label,
                    "ProgramArguments": [destPath],
                    "RunAtLoad": true,
                    "KeepAlive": true,
                ]
                if let root = existingRoot {
                    plist["WorkingDirectory"] = root
                    plist["EnvironmentVariables"] = ["SECURITY_ROBOT_ROOT": root]
                }
                let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try plistData.write(to: URL(fileURLWithPath: plistPath), options: .atomic)

                _ = run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
                try bundledVersion.write(toFile: versionFile, atomically: true, encoding: .utf8)
                Logger.app.info("MenuBarInstaller: installed SecurityRobotMenuBar v\(bundledVersion, privacy: .public)")
            } catch {
                Logger.app.error("MenuBarInstaller: failed to install menu-bar helper: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func run(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
