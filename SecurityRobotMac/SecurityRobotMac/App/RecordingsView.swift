import AVKit
import SwiftUI

/// Native AVPlayerView wrapped directly. This deliberately replaces
/// SwiftUI's `VideoPlayer`: VideoPlayer lives in the _AVKit_SwiftUI
/// framework, and its generic class metadata initialization aborted the
/// Swift runtime on first materialization (getSuperclassMetadata fatal —
/// the app binary links _AVKit_SwiftUI but not AVKit itself, so the
/// superclass AVPlayerView couldn't be found). Referencing AVPlayerView
/// here also force-links AVKit so the framework loads at launch.
struct PlayerContainerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.allowsVideoFrameAnalysis = false
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}

/// Recordings browser built around the session timeline: a coverage summary
/// and per-hour grid answer "was every hour recorded, did anything happen?",
/// and a master scrubber spans every segment so users scrub the whole
/// session — drag anywhere, auto-advance between files — without opening
/// individual clips. Per-segment integrity badges and the event list sit
/// below.
struct RecordingsView: View {
    @ObservedObject private var integrity = IntegrityManager.shared
    @StateObject private var sessions = LocalState<[URL]>([])
    @StateObject private var selectedSession = LocalState<URL?>(nil)
    @StateObject private var timeline = LocalState<SessionTimeline?>(nil)
    @StateObject private var sessionPlayer = SessionPlayer()

    var body: some View {
        HStack(spacing: 0) {
            sessionList
                .frame(width: 230)
            Divider()
            if let session = selectedSession.value {
                detail(for: session)
            } else {
                emptyState
            }
        }
        .onAppear(perform: reload)
        .onChange(of: selectedSession.value) { _, _ in reloadSessionDetail() }
    }

    // MARK: Session list

    private var sessionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Sessions")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(12)
            if sessions.value.isEmpty {
                Text("No sessions yet.\nArm the app to record.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
            } else {
                List(sessions.value, id: \.self, selection: selectedSession.binding) { session in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.lastPathComponent)
                            .font(.callout.weight(.medium))
                        Text("\(RecordingStore.shared.segments(in: session).count) segments · "
                             + RecordingStore.bytesDescription(RecordingStore.recursiveSize(of: session)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .tag(session)
                }
                .listStyle(.sidebar)
            }
        }
    }

    // MARK: Session detail

    private func detail(for session: URL) -> some View {
        VStack(spacing: 10) {
            if let timeline = timeline.value {
                summaryRow(timeline, session: session)
                if !timeline.hourBuckets.isEmpty {
                    HourGridView(buckets: timeline.hourBuckets, mode: timeline.mode) { hourStart in
                        seekAndPlay(hourStart)
                    }
                }
                PlayerContainerView(player: sessionPlayer.player)
                    .frame(height: 300)
                SessionTimelineView(timeline: timeline, player: sessionPlayer) { segment in
                    integrity.status(for: segment)
                }
                HSplitView {
                    segmentList(timeline)
                        .frame(minWidth: 340, idealWidth: 420)
                    eventList(timeline)
                        .frame(minWidth: 260, idealWidth: 320)
                }
                .frame(minHeight: 170)
            } else {
                ProgressView("Building timeline…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(12)
    }

    private func summaryRow(_ timeline: SessionTimeline, session: URL) -> some View {
        HStack(spacing: 8) {
            Text(session.lastPathComponent)
                .font(.headline)
            Text(timeline.mode.label)
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.secondary.opacity(0.15)))
            Spacer()
            Text("\(SessionTimelineView.duration(timeline.totalRecorded)) recorded")
            Text("· \(timeline.events.count) event\(timeline.events.count == 1 ? "" : "s")")
            gapSummary(timeline)
            droppedSummary(timeline)
            if timeline.mode == .events {
                Text("· camera off between events is by design")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout.monospacedDigit())
    }

    /// Gap count with the explained/unexplained split, so a sleep-caused
    /// hole reads as "that was the power button", not unexplained data loss.
    private func gapSummary(_ timeline: SessionTimeline) -> Text {
        if timeline.gaps.isEmpty {
            return Text("· no gaps ≥ \(Int(SessionTimeline.gapThreshold)) s")
                .foregroundStyle(Color.green)
        }
        let sleepGaps = timeline.gaps.filter { $0.cause != nil }.count
        let causeNote = sleepGaps > 0 ? " (\(sleepGaps) from system sleep)" : ""
        return Text("· \(timeline.gaps.count) gap\(timeline.gaps.count == 1 ? "" : "s")\(causeNote)")
            .foregroundStyle(Color.orange)
    }

    /// Internal-stall total, styled like the gap summary so a user reading
    /// "no gaps" isn't misled by time a stall ate inside one file.
    private func droppedSummary(_ timeline: SessionTimeline) -> Text? {
        guard timeline.totalDropped >= SessionTimeline.minDroppedSeconds else { return nil }
        let affected = timeline.spans.filter { $0.droppedSeconds > 0 }.count
        return Text("· ≈\(SessionTimelineView.duration(timeline.totalDropped)) dropped in \(affected) segment\(affected == 1 ? "" : "s") (stalls)")
            .foregroundStyle(Color.orange)
    }

    private func segmentList(_ timeline: SessionTimeline) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Segments")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 8)
            List(timeline.spans, id: \.segment) { span in
                segmentRow(span)
            }
            .listStyle(.inset)
        }
    }

    private func segmentRow(_ span: SessionTimeline.Span) -> some View {
        HStack(spacing: 8) {
            integrityBadge(for: span.segment)
            VStack(alignment: .leading, spacing: 1) {
                Text(span.segment.lastPathComponent)
                    .font(.callout)
                Text("\(SessionTimelineView.duration(span.duration)) · "
                     + RecordingStore.bytesDescription(fileSize(of: span.segment)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if span.droppedSeconds > 0 {
                    Text("≈\(SessionTimelineView.duration(span.droppedSeconds)) dropped inside (camera stall)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([span.segment])
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help("Reveal in Finder")
        }
        .contentShape(Rectangle())
        .onTapGesture { seekAndPlay(span.start) }
        .help(integrity.issue(for: span.segment) ?? "Click to play this segment")
    }

    private func eventList(_ timeline: SessionTimeline) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Events (\(timeline.events.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 8)
            if timeline.events.isEmpty {
                Text("No events recorded in this session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            } else {
                List(timeline.events.reversed()) { event in
                    Button {
                        seekAndPlay(event.timestamp)
                    } label: {
                        EventRow(event: event)
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.inset)
            }
        }
        .frame(minHeight: 160)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "film.stack")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("Select a session")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Helpers

    private func reload() {
        sessions.value = RecordingStore.shared.sessions()
        if selectedSession.value == nil {
            selectedSession.value = sessions.value.first
        }
        reloadSessionDetail()
    }

    private func reloadSessionDetail() {
        guard let session = selectedSession.value else {
            timeline.value = nil
            return
        }
        let newTimeline = SessionTimeline.build(from: session)
        timeline.value = newTimeline
        sessionPlayer.load(newTimeline)
    }

    private func seekAndPlay(_ date: Date) {
        sessionPlayer.seek(to: date)
        if !sessionPlayer.isPlaying {
            sessionPlayer.togglePlay()
        }
    }

    private func integrityBadge(for segment: URL) -> some View {
        Group {
            switch integrity.status(for: segment) {
            case .verified: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .tampered: Image(systemName: "xmark.shield.fill").foregroundStyle(.red)
            case nil: Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    private func fileSize(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }
}
