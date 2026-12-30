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

func autoArmOnLockSetting() -> Bool {
    (readSettings()["auto_arm_on_lock"] as? NSNumber)?.boolValue ?? true
}

func autoDisarmOnUnlockSetting() -> Bool {
    (readSettings()["auto_disarm_on_unlock"] as? NSNumber)?.boolValue ?? true
}

func armOnSleepSetting() -> Bool {
    (readSettings()["arm_on_sleep"] as? NSNumber)?.boolValue ?? false
}

func lastReviewedTs() -> TimeInterval {
    (readSettings()["last_reviewed_ts"] as? NSNumber)?.doubleValue ?? 0
}

func auditEvent(_ cmd: String, _ result: String) {
    try? fm.createDirectory(atPath: domDir, withIntermediateDirectories: true)
    let iso = ISO8601DateFormatter()
    let user = NSUserName()
    let entry: [String: String] = ["ts": iso.string(from: Date()), "cmd": cmd, "user": user, "result": result]
    guard let data = try? JSONSerialization.data(withJSONObject: entry),
          var line = String(data: data, encoding: .utf8) else { return }
    line += "\n"
    let path = domDir + "/audit.log"
    if !fm.fileExists(atPath: path) { fm.createFile(atPath: path, contents: nil) }
    if let fh = FileHandle(forWritingAtPath: path) {
        fh.seekToEndOfFile()
        fh.write(Data(line.utf8))
        try? fh.close()
    }
}

struct EventPreview {
    let kind: String
    let timestamp: Date
    let thumbnailPath: String?
}

func loadUnreviewedEvents(since cutoff: TimeInterval) -> [EventPreview] {
    var results: [EventPreview] = []
    let iso = ISO8601DateFormatter()

    // 1. SecurityRobotMac GUI app sessions (real-time person/motion/sound + thumbnails)
    let appRecordings = home + "/Library/Application Support/SecurityRobotMac/Recordings"
    if let sessions = try? fm.contentsOfDirectory(atPath: appRecordings) {
        for s in sessions where s.hasPrefix("session-") {
            let sDir = appRecordings + "/" + s
            let jsonl = sDir + "/events.jsonl"
            guard let text = try? String(contentsOfFile: jsonl, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                guard let d = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let kind = obj["kind"] as? String,
                      let ts = (obj["timestamp"] as? NSNumber)?.doubleValue,
                      ts > cutoff else { continue }
                var thumbPath: String? = nil
                if let thumb = obj["thumbnail"] as? String, !thumb.isEmpty {
                    let candidate = sDir + "/thumbnails/" + thumb
                    if fm.fileExists(atPath: candidate) { thumbPath = candidate }
                }
                results.append(EventPreview(kind: kind.capitalized,
                                            timestamp: Date(timeIntervalSince1970: ts),
                                            thumbnailPath: thumbPath))
            }
        }
    }

    // 2. CLI recordings/<day>/events.jsonl (motion/sound/person events if present)
    let cliRecs = appRoot + "/recordings"
    if let days = try? fm.contentsOfDirectory(atPath: cliRecs) {
        for day in days {
            let dDir = cliRecs + "/" + day
            let jsonl = dDir + "/events.jsonl"
            guard let text = try? String(contentsOfFile: jsonl, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                guard let d = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let ev = obj["event"] as? String,
                      ev == "person" || ev == "motion" || ev == "sound",
                      let tsStr = obj["ts"] as? String,
                      let date = iso.date(from: tsStr),
                      date.timeIntervalSince1970 > cutoff else { continue }
                var thumbPath: String? = nil
                if let file = obj["file"] as? String, file.hasSuffix(".jpg") {
                    let candidate = dDir + "/" + file
                    if fm.fileExists(atPath: candidate) { thumbPath = candidate }
                }
                results.append(EventPreview(kind: ev.capitalized, timestamp: date, thumbnailPath: thumbPath))
            }
        }
    }

    results.sort { $0.timestamp < $1.timestamp }
    return results
}

final class EventPopoverController: NSViewController {
    private let imageView = NSImageView()
    private let captionLabel = NSTextField(labelWithString: "No events")
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 0, target: nil, action: nil)
    private let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()
    var events: [EventPreview] = []
    var onOpenViewer: (() -> Void)?
    var onMarkReviewed: (() -> Void)?
    var onMouseExit: (() -> Void)?

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 236))
        imageView.frame = NSRect(x: 12, y: 68, width: 256, height: 156)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 8
        imageView.layer?.masksToBounds = true
        imageView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
        root.addSubview(imageView)

        captionLabel.frame = NSRect(x: 12, y: 44, width: 256, height: 18)
        captionLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        captionLabel.alignment = .center
        root.addSubview(captionLabel)

        slider.frame = NSRect(x: 12, y: 26, width: 256, height: 16)
        slider.target = self
        slider.action = #selector(scrubbed)
        slider.isContinuous = true
        root.addSubview(slider)

        let openBtn = NSButton(title: "Open viewer", target: self, action: #selector(openTapped))
        openBtn.bezelStyle = .rounded
        openBtn.controlSize = .small
        openBtn.frame = NSRect(x: 12, y: 2, width: 120, height: 22)
        root.addSubview(openBtn)

        let clearBtn = NSButton(title: "Mark reviewed", target: self, action: #selector(clearTapped))
        clearBtn.bezelStyle = .rounded
        clearBtn.controlSize = .small
        clearBtn.frame = NSRect(x: 148, y: 2, width: 120, height: 22)
        root.addSubview(clearBtn)

        self.view = root
    }

    func update(events: [EventPreview]) {
        self.events = events
        guard !events.isEmpty else {
            imageView.image = nil
            captionLabel.stringValue = "No new events"
            slider.isEnabled = false
            return
        }
        slider.isEnabled = events.count > 1
        slider.minValue = 0
        slider.maxValue = Double(max(0, events.count - 1))
        slider.doubleValue = Double(events.count - 1)
        showEvent(at: events.count - 1)
    }

    @objc private func scrubbed() {
        let idx = max(0, min(events.count - 1, Int(round(slider.doubleValue))))
        showEvent(at: idx)
    }

    private func showEvent(at idx: Int) {
        guard idx >= 0 && idx < events.count else { return }
        let ev = events[idx]
        captionLabel.stringValue = "\(ev.kind) · \(timeFmt.string(from: ev.timestamp))  (\(idx + 1)/\(events.count))"
        if let p = ev.thumbnailPath, let img = NSImage(contentsOfFile: p) {
            imageView.image = img
        } else {
            imageView.image = nil
        }
    }

    @objc private func openTapped() { onOpenViewer?() }
    @objc private func clearTapped() { onMarkReviewed?() }
}

final class HoverTrackView: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = area { removeTrackingArea(area) }
        let opts: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        let a = NSTrackingArea(rect: bounds, options: opts, owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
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
    var permItem: NSMenuItem!
    var viewerLine: NSMenuItem!
    var toggleItem: NSMenuItem!
    var autoArmItem: NSMenuItem!
    var armOnSleepItem: NSMenuItem!
    var autoDisarmItem: NSMenuItem!
    var markReviewedItem: NSMenuItem!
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
    private var sensorsGranted = true
    private var unreviewedEvents: [EventPreview] = []
    private var eventsCheckedAt = Date.distantPast
    private let popover = NSPopover()
    private let popoverVC = EventPopoverController()
    private var hoverTimer: Timer?
    private var isSleeping = false
    private var lastSleepOrWakeAt = Date.distantPast

    func applicationDidFinishLaunching(_ note: Notification) {
        menu.autoenablesItems = false
        let versionItem = NSMenuItem(title: "Version \(appVersion)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        lineItem = NSMenuItem(title: "Checking…", action: nil, keyEquivalent: "")
        permItem = NSMenuItem(title: "⚠️ Grant Camera & Mic Access…", action: #selector(grantPermissions), keyEquivalent: "")
        permItem.target = self
        permItem.isHidden = true
        toggleItem = NSMenuItem(title: "Arm", action: #selector(toggle), keyEquivalent: "")
        toggleItem.target = self
        markReviewedItem = NSMenuItem(title: "Mark events reviewed", action: #selector(markReviewed), keyEquivalent: "")
        markReviewedItem.target = self
        autoArmItem = NSMenuItem(title: "Auto-arm when Mac locks", action: #selector(toggleAutoArm), keyEquivalent: "")
        autoArmItem.target = self
        armOnSleepItem = NSMenuItem(title: "Auto-arm on system sleep", action: #selector(toggleArmOnSleep), keyEquivalent: "")
        armOnSleepItem.target = self
        autoDisarmItem = NSMenuItem(title: "Auto-disarm when Mac unlocks", action: #selector(toggleAutoDisarm), keyEquivalent: "")
        autoDisarmItem.target = self
        viewerLine = NSMenuItem(title: "Viewer — …", action: nil, keyEquivalent: "")
        viewerToggleItem = NSMenuItem(title: "Viewer: on/off", action: #selector(toggleViewer), keyEquivalent: "")
        viewerToggleItem.target = self
        rebuildItem = NSMenuItem(title: "Rebuild sessions now", action: #selector(rebuildNow), keyEquivalent: "")
        rebuildItem.target = self
        let graceHeader = NSMenuItem(title: "Arming grace (applies next arm)", action: nil, keyEquivalent: "")
        graceHeader.isEnabled = false
        var items: [NSMenuItem] = [lineItem, versionItem, permItem, NSMenuItem.separator(), toggleItem, markReviewedItem,
                                   NSMenuItem.separator(), autoArmItem, armOnSleepItem, autoDisarmItem, NSMenuItem.separator(),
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
        item.button?.font = NSFont.systemFont(ofSize: 13)

        // Hover preview popover for unreviewed event thumbnails.
        popover.behavior = .transient
        popover.contentViewController = popoverVC
        popoverVC.onOpenViewer = { [weak self] in
            self?.popover.performClose(nil)
            self?.openViewer()
        }
        popoverVC.onMarkReviewed = { [weak self] in
            self?.popover.performClose(nil)
            self?.markReviewed()
        }
        if let btn = item.button {
            let tracker = HoverTrackView(frame: btn.bounds)
            tracker.autoresizingMask = [.width, .height]
            tracker.onEnter = { [weak self] in
                guard let self = self, !self.unreviewedEvents.isEmpty else { return }
                self.hoverTimer?.invalidate()
                self.hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { _ in
                    guard let b = self.item.button, !self.popover.isShown else { return }
                    self.popoverVC.update(events: self.unreviewedEvents)
                    self.popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
                }
            }
            tracker.onExit = { [weak self] in
                self?.hoverTimer?.invalidate()
            }
            btn.addSubview(tracker)
        }

        // Auto-arm on screen lock & auto-disarm on screen unlock.
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            guard let self = self, autoArmOnLockSetting(), !self.armed() else { return }
            if !armOnSleepSetting() && (self.isSleeping || Date().timeIntervalSince(self.lastSleepOrWakeAt) < 5) {
                auditEvent("arm", "skipped_sleep_lock")
                return
            }
            auditEvent("arm", "auto_arm_on_lock")
            if self.supervisor.ownsRecorder {
                writeState(true)
            } else {
                DispatchQueue.global().async {
                    _ = runWithOutput(self.scriptsRootLegacy + "/arm", [])
                }
            }
            self.refreshMenu()
        }
        dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            guard let self = self, autoDisarmOnUnlockSetting(), self.armed() else { return }
            auditEvent("disarm", "auto_disarm_on_unlock")
            fm.createFile(atPath: appRoot + "/snapshot_request", contents: nil)
            if self.supervisor.ownsRecorder {
                writeState(false)
            } else {
                DispatchQueue.global().async {
                    _ = runWithOutput(self.scriptsRootLegacy + "/disarm", [])
                }
            }
            // Auto-rebuild the session viewer once the recorder finalizes its file.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.supervisor.runDailyIfDue(force: true)
            }
            self.refreshEvents(force: true)
            self.refreshMenu()
        }

        // Supervisor tick: reconcile recorder/viewer + daily due-check.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            self.supervisor.reconcile()
            self.supervisor.reconcileViewer()
            self.supervisor.runDailyIfDue()
            self.refreshEvents()
            self.refreshMenu()
        }
        // Track sleep/wake so system-sleep locks don't unexpectedly arm on wake
        // unless the user opted into "Auto-arm on system sleep".
        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.isSleeping = true
            self?.lastSleepOrWakeAt = Date()
        }
        // Catch-up when the Mac wakes from sleep.
        wsnc.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.isSleeping = false
            self.lastSleepOrWakeAt = Date()
            self.supervisor.runDailyIfDue()
            self.supervisor.reconcile()
            self.refreshEvents(force: true)
            self.refreshMenu()
        }
        refreshEvents(force: true)
        checkPermissions()
        refreshMenu()
    }

    func checkPermissions() {
        let bin = appRoot + "/timelapse"
        guard fm.isExecutableFile(atPath: bin) else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let rc = silent(bin, ["--check-permissions"])
            DispatchQueue.main.async {
                self?.sensorsGranted = (rc == 0)
                self?.refreshMenu()
            }
        }
    }

    @objc func grantPermissions() {
        let bin = appRoot + "/timelapse"
        guard fm.isExecutableFile(atPath: bin) else {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let rc = silent(bin, ["--request-permissions"])
            DispatchQueue.main.async {
                self?.sensorsGranted = (rc == 0)
                self?.refreshMenu()
                if rc != 0,
                   let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    func refreshEvents(force: Bool = false) {
        if !force && Date().timeIntervalSince(eventsCheckedAt) < 10 { return }
        eventsCheckedAt = Date()
        let cutoff = lastReviewedTs()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let evs = loadUnreviewedEvents(since: cutoff)
            DispatchQueue.main.async {
                self?.unreviewedEvents = evs
                self?.refreshMenu()
            }
        }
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
        let dot = busy ? "🟡" : (armed ? "🟢" : "🔴")
        let count = unreviewedEvents.count
        item.button?.title = count > 0 ? "\(dot) \(count)" : dot
        lineItem.title = armed ? "Recording — armed" : "Not recording — disarmed"
        lineItem.isEnabled = false
        permItem.isHidden = sensorsGranted
        toggleItem.title = armed ? "🔴 Disarm (Touch ID)" : "🟢 Arm"
        toggleItem.isEnabled = !busy
        markReviewedItem.isHidden = (count == 0)
        markReviewedItem.title = "Mark \(count) event\(count == 1 ? "" : "s") reviewed"
        autoArmItem.state = autoArmOnLockSetting() ? .on : .off
        armOnSleepItem.state = armOnSleepSetting() ? .on : .off
        armOnSleepItem.isEnabled = autoArmOnLockSetting()
        autoDisarmItem.state = autoDisarmOnUnlockSetting() ? .on : .off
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

    @objc func toggleAutoArm() {
        writeSetting("auto_arm_on_lock", !autoArmOnLockSetting())
        refreshMenu()
    }

    @objc func toggleArmOnSleep() {
        writeSetting("arm_on_sleep", !armOnSleepSetting())
        refreshMenu()
    }

    @objc func toggleAutoDisarm() {
        writeSetting("auto_disarm_on_unlock", !autoDisarmOnUnlockSetting())
        refreshMenu()
    }

    @objc func markReviewed() {
        writeSetting("last_reviewed_ts", Date().timeIntervalSince1970)
        unreviewedEvents = []
        refreshMenu()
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
                } else if wasArmed {
                    // Auto-rebuild the session viewer after a successful disarm.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        self?.supervisor.runDailyIfDue(force: true)
                    }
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
