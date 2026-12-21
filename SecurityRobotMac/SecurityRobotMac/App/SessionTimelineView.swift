import SwiftUI
import AVFoundation

/// The master scrubber: one bar spanning the whole session, with segment
/// blocks (integrity-colored), event pins, a live playhead, and drag-to-seek
/// at wall-clock resolution. Clicking/dragging a gap position clamps to the
/// nearest segment — the user never opens an individual file.
struct SessionTimelineView: View {
    let timeline: SessionTimeline
    @ObservedObject var player: SessionPlayer
    let integrity: (URL) -> Verifier.IntegrityStatus?

    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { geometry in
                let width = max(geometry.size.width, 1)
                ZStack(alignment: .topLeading) {
                    monitoringBar
                    segmentBlocks(width: width)
                    gapMarkers(width: width)
                    eventPins(width: width)
                    playhead(width: width)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let fraction = min(max(value.location.x / width, 0), 1)
                            player.seek(to: timeline.date(forFraction: Double(fraction)))
                        }
                )
            }
            .frame(height: 46)

            hourLabels
        }
    }

    // MARK: Layers

    /// The "monitoring" background: in event-clip mode the empty space is
    /// expected (camera off by design); in continuous mode gaps overlay it.
    private var monitoringBar: some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(Color.secondary.opacity(0.15))
            .frame(height: 20)
            .padding(.top, 22)
    }

    private func segmentBlocks(width: CGFloat) -> some View {
        ForEach(timeline.spans, id: \.segment) { span in
            let startX = x(for: span.start, width: width)
            let spanWidth = max(x(for: span.end, width: width) - startX, 2)
                RoundedRectangle(cornerRadius: 2)
                    .fill(Self.blockColor(integrity(span.segment)))
                    .frame(width: spanWidth, height: 20)
                    .offset(x: startX, y: 22)
                    .help(Self.spanHelp(span))
        }
    }

    @ViewBuilder
    private func gapMarkers(width: CGFloat) -> some View {
        if timeline.mode == .continuous {
            ForEach(timeline.gaps, id: \.start) { gap in
                let startX = x(for: gap.start, width: width)
                Rectangle()
                    .fill(Color.red.opacity(0.55))
                    .frame(width: max(x(for: gap.end, width: width) - startX, 1), height: 20)
                    .offset(x: startX, y: 22)
                    .help(gap.cause.map { "Gap: \(Self.duration(gap.duration)) — \($0)" }
                          ?? "Gap: \(Self.duration(gap.duration)) with no footage")
            }
        }
    }

    private func eventPins(width: CGFloat) -> some View {
        ForEach(timeline.events) { event in
            Circle()
                .fill(Self.pinColor(event.kind))
                .frame(width: 8, height: 8)
                .offset(x: x(for: event.timestamp, width: width) - 4, y: 7)
                .help("\(event.kind.label) at \(event.timestamp.formatted(date: .omitted, time: .standard)) — click near it to jump")
        }
    }

    @ViewBuilder
    private func playhead(width: CGFloat) -> some View {
        if let wallClock = player.currentWallClock {
            let clamped = min(max(wallClock, timeline.window.start), timeline.window.end)
            Rectangle()
                .fill(Color.primary.opacity(0.85))
                .frame(width: 2, height: 46)
                .offset(x: x(for: clamped, width: width) - 1, y: 0)
                .shadow(radius: 1)
        }
    }

    private var hourLabels: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let labelCount = max(2, Int(width / 90))
            let multiDay = timeline.window.end.timeIntervalSince(timeline.window.start) > 129_600
            ForEach(0..<labelCount, id: \.self) { index in
                let fraction = Double(index) / Double(max(labelCount - 1, 1))
                Text(Self.clockLabel(timeline.date(forFraction: fraction), multiDay: multiDay))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .offset(x: CGFloat(fraction) * width - 18, y: 0)
            }
        }
        .frame(height: 14)
    }

    // MARK: Helpers

    private func x(for date: Date, width: CGFloat) -> CGFloat {
        CGFloat(timeline.fraction(for: date)) * width
    }

    /// Segment block tooltip: length, integrity provenance, and internal
    /// stall time (frame-count shortfall the scrubber can't show as a gap
    /// because the file itself is continuous).
    static func spanHelp(_ span: SessionTimeline.Span) -> String {
        var text = "\(span.segment.lastPathComponent) · \(duration(span.duration))"
        if !span.signed { text += " · unsigned" }
        if span.droppedSeconds > 0 { text += " · ≈\(duration(span.droppedSeconds)) dropped inside (stall)" }
        return text
    }

    static func blockColor(_ status: Verifier.IntegrityStatus?) -> Color {
        switch status {
        case .verified: return Color.green.opacity(0.85)
        case .warning: return Color.orange.opacity(0.85)
        case .tampered: return Color.red.opacity(0.85)
        case nil: return Color.secondary.opacity(0.5)
        }
    }

    static func pinColor(_ kind: SecurityEvent.Kind) -> Color {
        switch kind {
        case .person: return .green
        case .motion: return .orange
        case .sound: return .blue
        }
    }

    static func clockLabel(_ date: Date, multiDay: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = multiDay ? "EEE d HH:mm" : "HH:mm"
        return formatter.string(from: date)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return "\(hours) h \(minutes) m" }
        if minutes > 0 { return "\(minutes) m \(secs) s" }
        return "\(secs) s"
    }
}

/// One cell per clock hour: green = fully recorded + quiet, blue-with-count =
/// recorded + events, amber = partial, red = uncovered (continuous mode
/// only — camera-off hours are by design in event-clip mode). Click a cell
/// to jump the player to that hour.
struct HourGridView: View {
    let buckets: [SessionTimeline.HourBucket]
    let mode: RecordingStore.RecordMode
    let onSelect: (Date) -> Void

    private static let hourLabelFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE d HH:00"
        return formatter
    }()

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 30), spacing: 4)],
                  alignment: .leading, spacing: 4) {
            ForEach(buckets) { bucket in
                RoundedRectangle(cornerRadius: 4)
                    .fill(color(bucket))
                    .frame(height: 28)
                    .overlay {
                        if bucket.eventCount > 0 {
                            Text("\(bucket.eventCount)")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .help(help(bucket))
                    .onTapGesture { onSelect(bucket.hourStart) }
            }
        }
    }

    private func color(_ bucket: SessionTimeline.HourBucket) -> Color {
        if bucket.coveredFraction >= 0.99 {
            return bucket.eventCount > 0 ? Color.blue.opacity(0.8) : Color.green.opacity(0.8)
        }
        if bucket.coveredSeconds > 0 { return Color.orange.opacity(0.7) }
        return mode == .continuous ? Color.red.opacity(0.7) : Color.secondary.opacity(0.25)
    }

    private func help(_ bucket: SessionTimeline.HourBucket) -> String {
        var text = "\(Self.hourLabelFormatter.string(from: bucket.hourStart)) · covered "
            + "\(Int((bucket.coveredFraction * 100).rounded()))% · \(bucket.eventCount) event(s)"
        if bucket.coveredSeconds == 0 && bucket.eventCount == 0 && mode == .events {
            text += " (camera off by design — listening)"
        }
        return text
    }
}
