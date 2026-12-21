import Foundation
import os

/// Owns the recordings directory: one folder per armed session, each holding
/// rotating `rec-*.mov` segments, per-segment `.sig.json` sidecars, the signed
/// `manifest.jsonl` hash chain, `events.jsonl`, and `thumbnails/`.
///
/// Port of the iPad `RecordingStore` with session folders added (one per arm
/// period) and the location moved to Application Support.
final class RecordingStore {
    static let shared = RecordingStore()

    // UserDefaults keys
    static let retentionKey = "securityrobotmac.retentionBytes"
    static let segmentSecondsKey = "securityrobotmac.segmentSeconds"
    static let recordModeKey = "securityrobotmac.recordMode"
    static let clipDurationKey = "securityrobotmac.clipDuration"
    static let soundThresholdKey = "securityrobotmac.soundThreshold"
    static let motionThresholdKey = "securityrobotmac.motionThreshold"
    static let personConfidenceKey = "securityrobotmac.personConfidence"
    static let armedFPSKey = "securityrobotmac.armedFPS"
    static let irNightModeKey = "securityrobotmac.irNightMode"

    enum RecordMode: String, CaseIterable, Identifiable {
        case events      // record a clip on person/motion/sound trigger
        case continuous  // always record rotating segments
        case monitor     // detections only, no recording

        var id: String { rawValue }

        var label: String {
            switch self {
            case .events: return "Event clips"
            case .continuous: return "Continuous"
            case .monitor: return "Monitor only"
            }
        }
    }

    let root: URL

    /// Session folder the recorder currently writes into (nil when disarmed).
    private(set) var currentSession: URL?

    private static let folderFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    private static let segmentFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SecurityRobotMac", isDirectory: true)
        root = appSupport.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    // MARK: Settings (UserDefaults-backed, read at use time so changes apply immediately)

    var retentionBytes: Int64 {
        get { UserDefaults.standard.object(forKey: Self.retentionKey) as? Int64 ?? 5_000_000_000 }
        set { UserDefaults.standard.set(newValue, forKey: Self.retentionKey) }
    }

    /// Rotation length for continuous mode (event clips use clipDuration).
    var segmentSeconds: Int {
        get { UserDefaults.standard.object(forKey: Self.segmentSecondsKey) as? Int ?? 900 }
        set { UserDefaults.standard.set(newValue, forKey: Self.segmentSecondsKey) }
    }

    var recordMode: RecordMode {
        get { RecordMode(rawValue: UserDefaults.standard.string(forKey: Self.recordModeKey) ?? "") ?? .events }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.recordModeKey) }
    }

    var clipDuration: TimeInterval {
        get { UserDefaults.standard.object(forKey: Self.clipDurationKey) as? Double ?? 60 }
        set { UserDefaults.standard.set(newValue, forKey: Self.clipDurationKey) }
    }

    var soundThresholdDB: Double {
        get { UserDefaults.standard.object(forKey: Self.soundThresholdKey) as? Double ?? -30 }
        set { UserDefaults.standard.set(newValue, forKey: Self.soundThresholdKey) }
    }

    /// Motion score (from the strided luma grid) as percent that counts as a trigger.
    var motionThresholdPercent: Double {
        get { UserDefaults.standard.object(forKey: Self.motionThresholdKey) as? Double ?? 2.0 }
        set { UserDefaults.standard.set(newValue, forKey: Self.motionThresholdKey) }
    }

    var personConfidence: Double {
        get { UserDefaults.standard.object(forKey: Self.personConfidenceKey) as? Double ?? 0.5 }
        set { UserDefaults.standard.set(newValue, forKey: Self.personConfidenceKey) }
    }

    /// Capture frame rate while armed. 1 fps ≈ iPad battery profile; the
    /// preview runs at this rate too — except there is no preview, so this
    /// directly scales camera + encoder draw.
    var armedFPS: Int {
        get { UserDefaults.standard.object(forKey: Self.armedFPSKey) as? Int ?? 2 }
        set { UserDefaults.standard.set(newValue, forKey: Self.armedFPSKey) }
    }

    /// Infrared night capture: armed sessions record brightened grayscale
    /// via an external 850 nm IR illuminator (custom exposure + frozen WB +
    /// gamma/grayscale tonemap; see `IRNight.swift` and CapturePipeline).
    /// Off by default — it needs the external hardware to produce anything.
    var irNightMode: Bool {
        get { UserDefaults.standard.bool(forKey: Self.irNightModeKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.irNightModeKey) }
    }

    // MARK: Sessions

    @discardableResult
    func beginSession() -> URL {
        let url = root.appendingPathComponent("session-" + Self.folderFormatter.string(from: Date()), isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        currentSession = url
        Logger.app.info("Session started: \(url.lastPathComponent, privacy: .public)")
        return url
    }

    func endSession() {
        currentSession = nil
    }

    /// Next segment URL in the current session; nil when no session is open.
    func newSegmentURL() -> URL? {
        guard let session = currentSession else { return nil }
        let name = "rec-" + Self.segmentFormatter.string(from: Date()) + ".mov"
        return session.appendingPathComponent(name)
    }

    // MARK: Listing (Recordings tab)

    /// All retained session folders, newest first.
    func sessions() -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey])) ?? []
        return contents
            .filter { $0.hasDirectoryPath && $0.lastPathComponent.hasPrefix("session-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Segments of a session, oldest first.
    func segments(in session: URL) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: session, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return contents
            .filter { $0.pathExtension == "mov" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func usedBytes() -> Int64 {
        Self.recursiveSize(of: root)
    }

    static func recursiveSize(of url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
                  values.isDirectory != true, let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    // MARK: Retention

    /// Deletes oldest sessions (whole folders — partial deletion would break
    /// a session's hash chain) until total usage fits the retention limit.
    func prune() {
        var total = usedBytes()
        guard total > retentionBytes else { return }
        let sessions = sessions().reversed() // oldest first
        for session in sessions {
            guard total > retentionBytes else { break }
            let size = Self.recursiveSize(of: session)
            try? FileManager.default.removeItem(at: session)
            total -= size
            Logger.app.info("Pruned old session \(session.lastPathComponent, privacy: .public) (retention)")
        }
    }

    // MARK: Formatting

    static func bytesDescription(_ bytes: Int64) -> String {
        if bytes >= 1_000_000_000 {
            return String(format: "%.2f GB", Double(bytes) / 1_000_000_000)
        }
        return String(format: "%.0f MB", Double(bytes) / 1_000_000)
    }
}
