import AppKit

// Security Robot menu-bar toggle — 🟢/🔴 in the top menu bar for people who
// never want to open a Terminal.
//
// Design rule: this is a REMOTE CONTROL, not a second brain. Every action
// shells out to the same ./arm and ./disarm scripts the Terminal uses, so
// Touch ID, the audit photo, the event journal, sender capture and the
// post-disarm consolidation keep their single implementation. The icon is
// state only: 🟢 recording · 🔴 disarmed · 🟡 switching.

// The binary installs to ~/Applications while the toolkit lives in the
// project folder — search the known homes for ./arm instead of trusting the
// binary's own directory.
let scriptsRoot: String = {
    let fm = FileManager.default
    let exe = Bundle.main.executablePath ?? ""
    var candidates = [(exe as NSString).deletingLastPathComponent]
    let home = fm.homeDirectoryForCurrentUser.path
    candidates.append(home + "/SecurityRobotMac/cli")   // current layout
    candidates.append(home + "/SecurityRobotMac")       // legacy layout
    for dir in candidates where fm.fileExists(atPath: dir + "/arm")
        && fm.fileExists(atPath: dir + "/disarm") {
        return dir
    }
    return candidates[0].isEmpty ? fm.currentDirectoryPath : candidates[0]
}()
// night_playback/ and the session logs live at the project root — one level
// above cli/ in the current layout, same folder in the legacy one.
let appRoot: String = {
    if scriptsRoot.hasSuffix("/cli") {
        return (scriptsRoot as NSString).deletingLastPathComponent
    }
    return scriptsRoot
}()

func silent(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

func capture(_ path: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}

final class Delegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var busy = false
    var lineItem: NSMenuItem!
    var toggleItem: NSMenuItem!

    func applicationDidFinishLaunching(_ note: Notification) {
        menu.autoenablesItems = false
        lineItem = NSMenuItem(title: "Checking…", action: nil, keyEquivalent: "")
        toggleItem = NSMenuItem(title: "Arm", action: #selector(toggle), keyEquivalent: "")
        toggleItem.target = self
        let open = NSMenuItem(title: "Open viewer", action: #selector(openViewer), keyEquivalent: "")
        open.target = self
        let status = NSMenuItem(title: "Status…", action: #selector(showStatus), keyEquivalent: "")
        status.target = self
        let quit = NSMenuItem(title: "Quit menu-bar control", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.items = [lineItem, NSMenuItem.separator(), toggleItem,
                      open, status, NSMenuItem.separator(), quit]
        item.menu = menu
        item.button?.font = NSFont.systemFont(ofSize: 15)
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in self.refresh() }
        refresh()
    }

    func armed() -> Bool {
        silent("/usr/bin/pgrep", ["-x", "timelapse"]) == 0
    }

    func refresh() {
        DispatchQueue.main.async {
            let armed = self.armed()
            self.item.button?.title = self.busy ? "🟡" : (armed ? "🟢" : "🔴")
            self.lineItem.title = armed
                ? "Recording — armed"
                : "Not recording — disarmed"
            self.toggleItem.title = armed ? "🔴 Disarm (Touch ID)" : "🟢 Arm"
            self.toggleItem.isEnabled = !self.busy
            self.menu.update()
        }
    }

    @objc func toggle() {
        let wasArmed = armed()
        busy = true
        refresh()
        DispatchQueue.global().async {
            _ = silent(scriptsRoot + "/" + (wasArmed ? "disarm" : "arm"), [])
            DispatchQueue.main.async {
                self.busy = false
                self.refresh()
            }
        }
    }

    @objc func openViewer() {
        // Prefer the always-on view server; fall back to the file itself.
        let up = silent("/usr/bin/curl", ["-s", "-m", "1", "-o", "/dev/null",
                                          "http://127.0.0.1:8766/"]) == 0
        if up {
            NSWorkspace.shared.open(URL(string: "http://127.0.0.1:8766/")!)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: appRoot + "/night_playback/index.html"))
        }
    }

    @objc func showStatus() {
        let text = capture(scriptsRoot + "/status", [])
        let alert = NSAlert()
        alert.messageText = "Security Robot — status"
        alert.alertStyle = .informational
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 320))
        let tv = NSTextView(frame: scroll.bounds)
        tv.isEditable = false
        tv.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.string = text.isEmpty ? "status unavailable" : text
        scroll.documentView = tv
        alert.accessoryView = scroll
        alert.runModal()
    }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
