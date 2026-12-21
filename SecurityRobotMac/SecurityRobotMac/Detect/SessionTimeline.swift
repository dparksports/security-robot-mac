import Foundation

/// Wall-clock timeline of one recorded session, built from the signed
/// segment sidecars (start/end wall clock per segment) plus the session's
/// event log. Pure model — exercised by the headless harness.
///
/// Powers the Recordings browser: coverage summary, per-hour grid, gap
/// detection, and the master scrubber that maps a wall-clock instant to the
/// segment covering it — so users scrub a whole session without opening
/// individual files.
final class SessionTimeline {
    struct Span: Equatable {
        let start: Date
        let end: Date
        let segment: URL
        /// false when the segment had no sidecar and the span was
        /// reconstructed from file timestamps (crash-interrupted segment).
        let signed: Bool
        /// Wall-clock seconds of footage the segment should contain but
        /// doesn't — frames lost to a camera stall *inside* the segment
        /// (no rotation happened, so no inter-segment gap was detected).
        /// 0 when the sidecar has no fps to compare against or the count
        /// is within tolerance. 0 for unsigned fallback spans.
        let droppedSeconds: TimeInterval

        init(start: Date, end: Date, segment: URL, signed: Bool,
             droppedSeconds: TimeInterval = 0) {
            self.start = start
            self.end = end
            self.segment = segment
            self.signed = signed
            self.droppedSeconds = droppedSeconds
        }

        var duration: TimeInterval { end.timeIntervalSince(start) }
    }

    struct HourBucket: Identifiable {
        let hourStart: Date
        let coveredSeconds: TimeInterval
        let eventCount: Int

        var id: TimeInterval { hourStart.timeIntervalSince1970 }
        var coveredFraction: Double { min(coveredSeconds / 3600, 1) }
    }

    struct Gap: Equatable {
        let start: Date
        let end: Date
        /// "system sleep" when a manifest sleep record lines up with the
        /// gap (armed-session power button /  Sleep / lid close); nil for
        /// unexplained holes.
        let cause: String?

        var duration: TimeInterval { end.timeIntervalSince(start) }
    }

    /// Spans shorter than this aren't reconstructed from file timestamps —
    /// creation == modification means the file never really recorded.
    static let minFallbackSpan: TimeInterval = 5
    /// Inter-segment silence below this isn't a gap (normal rotation overhead).
    static let gapThreshold: TimeInterval = 30
    /// Shortfall below this many frames isn't a drop — it's the fixed
    /// per-segment cost of writer warm-up and first/last-frame timing.
    /// Deliberately absolute, not proportional: frame shortfall in a healthy
    /// segment doesn't scale with segment length, and a percentage margin
    /// would swallow multi-minute stalls in long (hourly) segments.
    static let minMissingFrames = 6.0
    /// Internal stall must cost at least this much footage to be reported —
    /// below it the clip plays seamlessly enough not to matter.
    static let minDroppedSeconds: TimeInterval = 5

    let session: URL
    let mode: RecordingStore.RecordMode
    /// Sorted by start.
    let spans: [Span]
    /// Sorted by timestamp.
    let events: [SecurityEvent]
    /// Holes ≥ `gapThreshold` between consecutive spans.
    let gaps: [Gap]
    /// One bucket per calendar hour intersecting the window.
    let hourBuckets: [HourBucket]
    /// First span start → last span end.
    let window: (start: Date, end: Date)

    var totalRecorded: TimeInterval {
        spans.reduce(0) { $0 + $1.duration }
    }

    /// Sum of intra-segment stall time across the session (for the summary row).
    var totalDropped: TimeInterval {
        spans.reduce(0) { $0 + $1.droppedSeconds }
    }

    // MARK: Build

    /// Frames lost to a stall inside a segment, as wall-clock seconds.
    ///
    /// PTS can't catch this: buffers carry camera-clock timestamps, so after
    /// a stall + watchdog restart the first/last PTS still bracket the whole
    /// wall-clock span — only the *count* is short. The sidecar's `fps` (the
    /// rate the pipeline throttled to) says how many frames the span should
    /// hold; `frames` says how many it got. Old sidecars (no `fps`) and
    /// unsigned fallback spans report 0 — nothing to compare against.
    private static func droppedSeconds(in record: SegmentRecord, duration: TimeInterval) -> TimeInterval {
        guard let fps = record.fps, fps > 0, duration >= minFallbackSpan else { return 0 }
        let missing = duration * fps - Double(record.frames)
        guard missing >= minMissingFrames else { return 0 }
        let dropped = min(missing / fps, duration)
        return dropped >= minDroppedSeconds ? dropped : 0
    }

    static func build(from session: URL) -> SessionTimeline {
        var spans: [Span] = []
        for segment in RecordingStore.shared.segments(in: session) {
            if let sidecar = SegmentRecord.loadSidecar(for: segment),
               sidecar.record.endWallClock > sidecar.record.startWallClock {
                let duration = sidecar.record.endWallClock.timeIntervalSince(sidecar.record.startWallClock)
                spans.append(Span(start: sidecar.record.startWallClock,
                                  end: sidecar.record.endWallClock,
                                  segment: segment,
                                  signed: true,
                                  droppedSeconds: droppedSeconds(in: sidecar.record, duration: duration)))
            } else if let attributes = try? FileManager.default.attributesOfItem(atPath: segment.path),
                      let created = attributes[.creationDate] as? Date,
                      let modified = attributes[.modificationDate] as? Date,
                      modified.timeIntervalSince(created) >= minFallbackSpan {
                spans.append(Span(start: created,
                                  end: modified,
                                  segment: segment,
                                  signed: false))
            }
        }
        spans.sort { $0.start < $1.start }

        let events = EventRecorder.events(in: session).sorted { $0.timestamp < $1.timestamp }
        let mode = readMode(from: session)
        let window = spans.isEmpty
            ? (start: Date(), end: Date())
            : (start: spans[0].start, end: spans[spans.count - 1].end)

        var gaps: [Gap] = []
        let sleepDates = readSleepDates(from: session)
        for (index, span) in spans.enumerated() where index > 0 {
            let previous = spans[index - 1]
            let gap = span.start.timeIntervalSince(previous.end)
            if gap >= gapThreshold {
                // A sleep record lands just before the gap opens (the
                // segment was sealed at sleep time), so look slightly back.
                let caused = sleepDates.contains { sleepDate in
                    sleepDate >= previous.end.addingTimeInterval(-60) && sleepDate <= span.start
                }
                gaps.append(Gap(start: previous.end, end: span.start,
                                cause: caused ? "system sleep" : nil))
            }
        }

        var buckets: [HourBucket] = []
        if window.end > window.start {
            let calendar = Calendar.current
            var hourStart = calendar.dateInterval(of: .hour, for: window.start)?.start ?? window.start
            while hourStart < window.end {
                let hourEnd = calendar.date(byAdding: .hour, value: 1, to: hourStart)
                    ?? hourStart.addingTimeInterval(3600)
                var covered: TimeInterval = 0
                for span in spans {
                    let overlapStart = max(span.start, hourStart)
                    let overlapEnd = min(span.end, hourEnd)
                    if overlapEnd > overlapStart {
                        covered += overlapEnd.timeIntervalSince(overlapStart)
                    }
                }
                let eventCount = events.filter {
                    $0.timestamp >= hourStart && $0.timestamp < hourEnd
                }.count
                buckets.append(HourBucket(hourStart: hourStart,
                                          coveredSeconds: covered,
                                          eventCount: eventCount))
                hourStart = hourEnd
            }
        }

        return SessionTimeline(session: session, mode: mode, spans: spans,
                               events: events, gaps: gaps,
                               hourBuckets: buckets, window: window)
    }

    /// Reads `mode=…` from the signed manifest's header line — coverage
    /// semantics depend on it (gaps are problems in continuous mode, but
    /// camera-off time is by design in event-clip mode).
    private static func readMode(from session: URL) -> RecordingStore.RecordMode {
        guard let data = try? Data(contentsOf: session.appendingPathComponent("manifest.jsonl")),
              let firstLine = data.split(separator: UInt8(ascii: "\n")).first,
              let line = try? JSONDecoder().decode(ManifestLine.self, from: Data(firstLine)),
              let info = line.info else {
            return .events
        }
        for token in info.split(separator: " ") {
            if token.hasPrefix("mode="),
               let mode = RecordingStore.RecordMode(rawValue: String(token.dropFirst("mode=".count))) {
                return mode
            }
        }
        return .events
    }

    /// Wall-clock instants of `sleep` manifest records (system-sleep
    /// interruptions written by the capture pipeline while armed).
    private static func readSleepDates(from session: URL) -> [Date] {
        guard let data = try? Data(contentsOf: session.appendingPathComponent("manifest.jsonl")) else {
            return []
        }
        return data.split(separator: UInt8(ascii: "\n")).compactMap { raw in
            guard let line = try? JSONDecoder().decode(ManifestLine.self, from: Data(raw)),
                  line.type == ManifestLine.typeSleep else { return nil }
            return Date(timeIntervalSince1970: line.unixTime)
        }
    }

    private init(session: URL, mode: RecordingStore.RecordMode, spans: [Span],
                 events: [SecurityEvent], gaps: [Gap],
                 hourBuckets: [HourBucket], window: (start: Date, end: Date)) {
        self.session = session
        self.mode = mode
        self.spans = spans
        self.events = events
        self.gaps = gaps
        self.hourBuckets = hourBuckets
        self.window = window
    }

    // MARK: Mapping (scrubber + playback)

    /// 0...1 position of a wall-clock instant inside the session window.
    func fraction(for date: Date) -> Double {
        let length = window.end.timeIntervalSince(window.start)
        guard length > 0 else { return 0 }
        let offset = date.timeIntervalSince(window.start)
        return min(max(offset / length, 0), 1)
    }

    /// Inverse of `fraction(for:)`.
    func date(forFraction fraction: Double) -> Date {
        let length = window.end.timeIntervalSince(window.start)
        return window.start.addingTimeInterval(length * min(max(fraction, 0), 1))
    }

    /// The segment covering this instant, or nil when the instant falls in
    /// a gap (callers clamp with `nearestSpan(to:)`).
    func span(containing date: Date) -> Span? {
        spans.first { $0.start <= date && date < $0.end }
    }

    func span(after span: Span) -> Span? {
        guard let index = spans.firstIndex(where: { $0.segment == span.segment }),
              index + 1 < spans.count else { return nil }
        return spans[index + 1]
    }

    /// Closest span for clamping scrub positions that land in a gap.
    func nearestSpan(to date: Date) -> Span? {
        spans.min { lhs, rhs in
            distance(from: date, to: lhs) < distance(from: date, to: rhs)
        }
    }

    private func distance(from date: Date, to span: Span) -> TimeInterval {
        if date < span.start { return span.start.timeIntervalSince(date) }
        if date > span.end { return date.timeIntervalSince(span.end) }
        return 0
    }
}
