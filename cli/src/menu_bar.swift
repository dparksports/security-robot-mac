import AppKit

// Security Robot menu-bar supervisor — 🟢/🔴 in the top menu bar, and the
// ONE background app behind the whole robot.
//
// Design rule: this is the user's remote control AND the supervisor of the
// robot's working children. The heavy lifting stays in the project scripts
// and tools (no logic duplicated here):
//   • Recorder child   → cli/run_timelapse.sh   (spawned while armed)
//   • Viewer child     → analysis/session_player.py --serve 8766
//   • Daily build      → analysis/detect.sh --play --retention 14 at 09:00
//                        (+ catch-up on wake if the Mac slept through it)
// ./arm and ./disarm flip a state file this app watches — the same scripts
// keep Touch ID, audit photos and journaling when used from the Terminal.
//
// Legacy mode: if the old com.securityrobot.armed LaunchAgent is still
// installed, recording is managed by launchd and the toggle simply shells
// out to ./arm / ./disarm as before.

let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser.path
let domDir = home + "/.securityrobot"

// ── roots ────────────────────────────────────────────────────────────────────
// The binary installs to ~/Applications while the toolkit lives in the
// project folder — search the known homes for ./arm instead of trusting the
// binary's own directory.
let scriptsRoot: String = {
    var candidates: [String] = []
    if let env = ProcessInfo.processInfo.environment["SECURITY_ROBOT_ROOT"], !env.isEmpty {
        candidates.append(env + "/cli")
        candidates.append(env)
    }
    let cwd = fm.currentDirectoryPath
    candidates.append(cwd + "/cli")
    candidates.append(cwd)
    candidates.append(((Bundle.main.executablePath ?? "") as NSString).deletingLastPathComponent)
    candidates.append(home + "/SecurityRobotMac/cli")   // current layout
    candidates.append(home + "/SecurityRobotMac")       // legacy layout
    for dir in candidates where fm.fileExists(atPath: dir + "/arm")
        && fm.fileExists(atPath: dir + "/disarm") {
        return dir
    }
    return candidates.first ?? cwd
}()
// night_playback/, .venv/, analysis/ live at the project root — one level
// above cli/ in the current layout, same folder in the legacy one.
let appRoot: String = {
    if scriptsRoot.hasSuffix("/cli") {
        return (scriptsRoot as NSString).deletingLastPathComponent
    }
    return scriptsRoot
}()
let legacyAgentInstalled: Bool = {
    fm.fileExists(atPath: home + "/Library/LaunchAgents/com.securityrobot.armed.plist")
}()

// ── shell helpers ────────────────────────────────────────────────────────────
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
    return runWithOutput(path, args).1
}

func runWithOutput(_ path: String, _ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func recorderAlive() -> Bool {
    silent("/usr/bin/pgrep", ["-x", "timelapse"]) == 0
}

// ── state + settings files ───────────────────────────────────────────────────
let stateFile = domDir + "/armed"
let settingsFile = domDir + "/settings.json"
let lastDailyFile = domDir + "/last_daily"

func desiredArmed() -> Bool {
    guard let s = try? String(contentsOfFile: stateFile, encoding: .utf8) else { return false }
    return s.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("armed")
}

func writeState(_ armed: Bool) {
    try? fm.createDirectory(atPath: domDir, withIntermediateDirectories: true)
    let stamp = DateFormatter.ymdHms.string(from: Date())
    try? "\(armed ? "armed" : "disarmed") \(stamp)\n".write(toFile: stateFile, atomically: true, encoding: .utf8)
}

func readSettings() -> [String: Any] {
    guard let data = fm.contents(atPath: settingsFile),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return obj
}

func writeSetting(_ key: String, _ value: Any) {
    var settings = readSettings()
    settings[key] = value
    try? fm.createDirectory(atPath: domDir, withIntermediateDirectories: true)
    if let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: URL(fileURLWithPath: settingsFile))
    }
}

func graceSetting() -> Int {
    (readSettings()["grace_seconds"] as? NSNumber)?.intValue ?? 30
}

func viewerEnabledSetting() -> Bool {
    (readSettings()["viewer_enabled"] as? NSNumber)?.boolValue ?? true
}

extension DateFormatter {
    static let ymdHms: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
}

// ── the supervisor ───────────────────────────────────────────────────────────
final class Supervisor {
    private var recorderChild: Process?
    private var recorderLog: FileHandle?
    private var recorderLastSpawn = Date.distantPast
    var viewerChild: Process?
    private var viewerLastSpawn = Date.distantPast
    private var dailyBusy = false
    private(set) var lastDaily: Date?

    init() {
        if let s = try? String(contentsOfFile: lastDailyFile, encoding: .utf8),
           let d = DateFormatter.ymdHms.date(from: s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            lastDaily = d
        }
    }

    // The recorder is owned only when the legacy armed agent is absent.
    var ownsRecorder: Bool { !legacyAgentInstalled }

    func reconcile() {
        guard ownsRecorder else { return }
        let want = desiredArmed()
        let alive = recorderAlive()
        if want && !alive && Date().timeIntervalSince(recorderLastSpawn) > 15 {
            spawnRecorder()
        }
        if !want && alive {
            // TERM the launcher; its trap TERMs the recorder, which finalizes.
            _ = silent("/usr/bin/pkill", ["-TERM", "-f", "run_timelapse.sh"])
            _ = silent("/usr/bin/pkill", ["-TERM", "-x", "timelapse"])
        }
    }

    private func spawnRecorder() {
        recorderLastSpawn = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: scriptsRoot + "/run_timelapse.sh")
        p.currentDirectoryURL = URL(fileURLWithPath: appRoot)
        try? fm.createDirectory(atPath: appRoot + "/recordings", withIntermediateDirectories: true)
        let logPath = appRoot + "/armed_session.log"
        if !fm.fileExists(atPath: logPath) {
            fm.createFile(atPath: logPath, contents: nil)
        }
        recorderLog?.closeFile()
        recorderLog = FileHandle(forWritingAtPath: logPath)
        p.standardOutput = recorderLog
        p.standardError = recorderLog
        do {
            try p.run()
            recorderChild = p
        } catch {
            recorderChild = nil
        }
    }

    // Viewer child
    func reconcileViewer() {
        guard viewerEnabledSetting() else { return }
        if viewerChild == nil || !viewerChild!.isRunning {
            guard Date().timeIntervalSince(viewerLastSpawn) > 10 else { return }
            viewerLastSpawn = Date()
            let p = Process()
            p.executableURL = URL(fileURLWithPath: appRoot + "/.venv/bin/python")
            p.arguments = [appRoot + "/analysis/session_player.py", "--serve", "8766"]
            p.currentDirectoryURL = URL(fileURLWithPath: appRoot)
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                viewerChild = p
            } catch {
                viewerChild = nil
            }
        }
    }

    func viewerChildRunning() -> Bool {
        viewerChild?.isRunning ?? false
    }

    // Daily build at 09:00 local (or forced from the menu).
    func runDailyIfDue(force: Bool = false) {
        if dailyBusy && !force { return }
        let now = Date()
        let last = lastDaily ?? .distantPast
        let todayNine = Calendar.current.startOfDay(for: now).addingTimeInterval(9 * 3600)
        let due = force || (now >= todayNine && last < todayNine)
        guard due else { return }
        dailyBusy = true
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [appRoot + "/analysis/detect.sh", "--play", "--retention", "14"]
            p.currentDirectoryURL = URL(fileURLWithPath: appRoot)
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
            let stamp = DateFormatter.ymdHms.string(from: Date())
            try? "\(stamp)\n".write(toFile: lastDailyFile, atomically: true, encoding: .utf8)
            self.lastDaily = Date()
            self.dailyBusy = false
        }
    }
}

// ── app delegate / menu ──────────────────────────────────────────────────────
final class Delegate: NSObject, NSApplicationDelegate {
    let supervisor = Supervisor()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var busy = false
    var lineItem: NSMenuItem!
    var viewerLine: NSMenuItem!
    var toggleItem: NSMenuItem!
    var viewerToggleItem: NSMenuItem!
    var rebuildItem: NSMenuItem!
    var graceItems: [NSMenuItem] = []
    let graceChoices: [(String, Int)] = [("Off (record at once)", 0), ("15 s", 15), ("30 s", 30),
                                         ("60 s", 60), ("2 min", 120), ("5 min", 300)]
    private let appVersion: String = {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
    }()
    private var viewerCheckAt = Date.distantPast
    private var viewerCheckUp = false

    func applicationDidFinishLaunching(_ note: Notification) {
        menu.autoenablesItems = false
        let versionItem = NSMenuItem(title: "Version \(appVersion)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        lineItem = NSMenuItem(title: "Checking…", action: nil, keyEquivalent: "")
        toggleItem = NSMenuItem(title: "Arm", action: #selector(toggle), keyEquivalent: "")
        toggleItem.target = self
        viewerLine = NSMenuItem(title: "Viewer — …", action: nil, keyEquivalent: "")
        viewerToggleItem = NSMenuItem(title: "Viewer: on/off", action: #selector(toggleViewer), keyEquivalent: "")
        viewerToggleItem.target = self
        rebuildItem = NSMenuItem(title: "Rebuild sessions now", action: #selector(rebuildNow), keyEquivalent: "")
        rebuildItem.target = self
        let graceHeader = NSMenuItem(title: "Arming grace (applies next arm)", action: nil, keyEquivalent: "")
        graceHeader.isEnabled = false
        var items: [NSMenuItem] = [lineItem, versionItem, NSMenuItem.separator(), toggleItem, NSMenuItem.separator(),
                                   viewerLine, viewerToggleItem, rebuildItem, NSMenuItem.separator(), graceHeader]
        for (label, seconds) in graceChoices {
            let mi = NSMenuItem(title: label, action: #selector(setGrace(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = seconds
            graceItems.append(mi)
            items.append(mi)
        }
        let open = NSMenuItem(title: "Open viewer", action: #selector(openViewer), keyEquivalent: "")
        open.target = self
        let status = NSMenuItem(title: "Status…", action: #selector(showStatus), keyEquivalent: "")
        status.target = self
        let quit = NSMenuItem(title: "Quit (stops supervision)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        items += [NSMenuItem.separator(), open, status, NSMenuItem.separator(), quit]
        menu.items = items
        item.menu = menu
        item.button?.font = NSFont.systemFont(ofSize: 15)

        // Supervisor tick: reconcile recorder/viewer + daily due-check.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            self.supervisor.reconcile()
            self.supervisor.reconcileViewer()
            self.supervisor.runDailyIfDue()
            self.refreshMenu()
        }
        // Catch-up when the Mac wakes from sleep.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            self.supervisor.runDailyIfDue()
            self.supervisor.reconcile()
            self.refreshMenu()
        }
        refreshMenu()
    }

    func armed() -> Bool {
        if supervisor.ownsRecorder {
            // owned: the state file is the truth (the child may be mid-spawn)
            return desiredArmed() && (recorderAlive() || busy)
        }
        return recorderAlive()
    }

    // The port check spawns curl — cache it so the 2 s tick stays cheap.
    func viewerUp() -> Bool {
        if Date().timeIntervalSince(viewerCheckAt) < 15 {
            return viewerCheckUp
        }
        viewerCheckAt = Date()
        viewerCheckUp = silent("/usr/bin/curl", ["-s", "-m", "1", "-o", "/dev/null",
                                                 "http://127.0.0.1:8766/"]) == 0
        return viewerCheckUp
    }

    func refreshMenu() {
        let armed = self.armed()
        let up = viewerUp()
        item.button?.title = busy ? "🟡" : (armed ? "🟢" : "🔴")
        lineItem.title = armed ? "Recording — armed" : "Not recording — disarmed"
        lineItem.isEnabled = false
        toggleItem.title = armed ? "🔴 Disarm (Touch ID)" : "🟢 Arm"
        toggleItem.isEnabled = !busy
        viewerLine.title = up ? "Viewer — serving at :8766"
                              : (viewerEnabledSetting() ? "Viewer — starting…" : "Viewer — off")
        viewerToggleItem.title = viewerEnabledSetting() ? "Viewer: turn off" : "Viewer: turn on"
        let grace = graceSetting()
        for mi in graceItems {
            let secs = mi.representedObject as? Int ?? -1
            mi.state = secs == grace ? .on : .off
        }
        menu.update()
    }

    @objc func toggle() {
        let wasArmed = armed()
        busy = true
        refreshMenu()
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            var failureOutput: String? = nil
            if self.supervisor.ownsRecorder && !wasArmed {
                // supervisor mode arming: flip the state file; the reconcile
                // loop spawns the recorder within one tick
                writeState(true)
                Thread.sleep(forTimeInterval: 3)   // give the spawner a tick
            } else {
                // Disarming ALWAYS goes through cli/disarm -> security_auth
                // (Touch ID fingerprint only, no PIN/password fallback, plus
                // audit photo and audit.log).
                let (rc, out) = runWithOutput(self.scriptsRootLegacy + "/" + (wasArmed ? "disarm" : "arm"), [])
                if rc != 0 {
                    failureOutput = out.trimmingCharacters(in: .whitespacesAndNewlines)
                    if failureOutput?.isEmpty ?? true {
                        failureOutput = "Command exited with code \(rc). Run ./cli/status --diagnose for details."
                    }
                }
            }
            DispatchQueue.main.async {
                self.busy = false
                self.refreshMenu()
                if let err = failureOutput {
                    let alert = NSAlert()
                    alert.messageText = wasArmed ? "Security Robot — Disarm failed" : "Security Robot — Arm failed"
                    alert.informativeText = err
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            }
        }
    }

    // In legacy mode scriptsRoot points at the toolkit already; kept as a
    // separate name so the async block reads clearly.
    private var scriptsRootLegacy: String { scriptsRoot }

    @objc func toggleViewer() {
        let enabling = !viewerEnabledSetting()
        writeSetting("viewer_enabled", enabling)
        if !enabling { supervisor.viewerChild?.terminate() }
        refreshMenu()
    }

    @objc func rebuildNow() {
        supervisor.runDailyIfDue(force: true)
    }

    @objc func setGrace(_ sender: NSMenuItem) {
        guard let secs = sender.representedObject as? Int else { return }
        writeSetting("grace_seconds", secs)
        refreshMenu()
    }

    @objc func openViewer() {
        if viewerUp() {
            NSWorkspace.shared.open(URL(string: "http://127.0.0.1:8766/")!)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: appRoot + "/night_playback/index.html"))
        }
    }

    @objc func showStatus() {
        var text = capture(scriptsRoot + "/status", [])
        text += "\nversion    : \(appVersion)"
        text += "\nsupervisor : owns recorder = \(supervisor.ownsRecorder ? "yes" : "no (legacy launchd)")"
        text += "\nviewer     : \(viewerUp() ? "serving :8766" : (viewerEnabledSetting() ? "starting/stopped" : "off"))"
        if let d = supervisor.lastDaily {
            text += "\nlast daily : " + DateFormatter.ymdHms.string(from: d)
        }
        text += "\ngrace      : \(graceSetting()) s"
        let alert = NSAlert()
        alert.messageText = "Security Robot — status"
        alert.alertStyle = .informational
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: 340))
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
