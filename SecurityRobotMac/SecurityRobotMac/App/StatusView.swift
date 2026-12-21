import SwiftUI

/// Battery-first dashboard — no camera preview. The display is the biggest
/// power draw on a Mac, and the capture pipeline doesn't need it, so this
/// tab shows arm state, recording status, and detection numbers as text
/// (cheap ~1 Hz updates) plus the live event feed. Arm/disarm controls live
/// in the RootView toolbar so they're reachable from any tab.
struct StatusView: View {
    @ObservedObject private var pipeline = CapturePipeline.shared
    @ObservedObject private var arming = ArmingController.shared
    @ObservedObject private var feed = EventFeed.shared
    @ObservedObject private var network = NetworkGate.shared
    @ObservedObject private var power = PowerMonitor.shared
    @ObservedObject private var sleepMonitor = SleepInterruptionMonitor.shared
    @StateObject private var showingChangePasscode = LocalState(false)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !pipeline.permissionGranted {
                    permissionCard
                }
                if arming.state == .countdown {
                    countdownCard
                }
                if arming.state == .armed, let interruption = sleepMonitor.current {
                    sleepInterruptionCard(interruption)
                }
                stateCard
                if pipeline.irNightActive {
                    irNightCard
                }
                detectionCard
                eventCard
            }
            .padding(20)
        }
        .sheet(isPresented: showingChangePasscode.binding) { ChangePasscodeSheet() }
    }

    // MARK: Sleep interruption

    /// Visible while armed after an explicit sleep (accidental power
    /// button,  Sleep, lid close): what happened, what's saved, and that
    /// recording self-resumes — so the user doesn't re-arm blindly.
    private func sleepInterruptionCard(_ interruption: SleepInterruptionMonitor.Interruption) -> some View {
        GroupBox {
            HStack(spacing: 10) {
                Image(systemName: "zzz")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recording interrupted by system sleep")
                        .font(.headline)
                    Text(Self.interruptionDescription(interruption))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private static func interruptionDescription(_ interruption: SleepInterruptionMonitor.Interruption) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let stopped = "Stopped at \(formatter.string(from: interruption.sleepAt)). Footage so far is saved"
        if let wakeAt = interruption.wakeAt {
            return stopped + " — resumed at \(formatter.string(from: wakeAt)). Camera starts once the Mac is unlocked."
        }
        return stopped + "; recording resumes automatically on wake."
    }

    // MARK: Permission

    private var permissionCard: some View {
        GroupBox {
            HStack(spacing: 10) {
                Image(systemName: "video.slash")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Camera permission required")
                        .font(.headline)
                    Text("Allow access in System Settings → Privacy & Security → Camera (and Microphone), then relaunch. Arming is disabled until then.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Countdown

    private var countdownCard: some View {
        GroupBox {
            HStack(spacing: 16) {
                Text("ARMING")
                    .font(.title3.weight(.heavy))
                    .foregroundStyle(.red)
                Text("\(arming.countdownRemaining)")
                    .font(.system(size: 44, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.red)
                Text("— arm/disarm and detection are unavailable until armed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    // MARK: State

    private var stateCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(arming.state == .armed ? Color.red : Color.green)
                        .frame(width: 12, height: 12)
                    Text(arming.state == .armed ? "ARMED" : "Disarmed")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(arming.state == .armed ? Color.red : Color.green)
                    Spacer()
                    Text(RecordingStore.shared.recordMode.label)
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    if pipeline.irNightActive {
                        Label("IR", systemImage: "moon.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.indigo)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.indigo.opacity(0.15)))
                    }
                    if arming.state == .armed && network.blocked {
                        Label("network gated", systemImage: "network.slash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if arming.passcodeIsDefault {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.title3)
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Factory default passcode is still in use — anyone could disarm the camera.")
                                .font(.caption.weight(.semibold))
                            Text("Set your own 4-digit passcode; it guards disarm and alarm cancellation.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Change passcode…") { showingChangePasscode.value = true }
                            .controlSize(.small)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
                }

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("Recording").foregroundStyle(.secondary)
                        Text(pipeline.isRecording
                             ? pipeline.currentSegmentName
                             : (arming.state == .armed ? "waiting for trigger" : "—"))
                            .font(.callout.monospaced())
                    }
                    GridRow {
                        Text("Capture").foregroundStyle(.secondary)
                        Text(arming.state == .armed
                             ? "\(RecordingStore.shared.armedFPS) fps · camera on"
                             : "camera + mic off (idle)")
                    }
                    GridRow {
                        Text("Frames written").foregroundStyle(.secondary)
                        Text("\(pipeline.framesWritten)").font(.callout.monospacedDigit())
                    }
                    GridRow {
                        Text("Last frame").foregroundStyle(.secondary)
                        Text(pipeline.lastFrameAt?
                            .formatted(date: .omitted, time: .standard) ?? "—")
                    }
                    GridRow {
                        Text("Storage used").foregroundStyle(.secondary)
                        Text(RecordingStore.bytesDescription(RecordingStore.shared.usedBytes()))
                    }
                    GridRow {
                        Text("Power").foregroundStyle(.secondary)
                        Text(power.hasBattery
                             ? "\(power.displayLevel)%\(power.isCharging ? " · charging" : "")\(power.isCritical ? " · LOW" : "")"
                             : "AC power")
                    }
                }
                .font(.callout)
            }
            .padding(6)
        }
    }

    // MARK: IR night capture

    /// Visible while armed with IR night capture on: tells the user the
    /// grayscale look is expected, surfaces the live night-check diagnosis
    /// (illuminator wavelength/power/aim verification), and shows scene
    /// brightness so the illuminator can be aimed from this screen instead
    /// of a guess and a trip outside.
    private var irNightCard: some View {
        GroupBox {
            HStack(spacing: 10) {
                Image(systemName: "moon.haze.fill")
                    .font(.title2)
                    .foregroundStyle(.indigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Infrared night capture active")
                        .font(.headline)
                    Text("Recording brightened grayscale from your IR illuminator — clips and detection photos are grayscale by design.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if let check = pipeline.irNightCheck {
                        Label(check.message,
                              systemImage: check.isHealthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(check.isHealthy ? Color.green : Color.orange)
                    }
                    Text("Scene brightness: \(Int(pipeline.irSceneBrightness))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Detection numbers (text only — no video rendering)

    private var detectionCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("Detection")
                    .font(.headline)
                if arming.state == .armed {
                    HStack(spacing: 24) {
                        Label(String(format: "Motion %.1f%%", pipeline.motionPercent),
                              systemImage: "motion")
                        Label(pipeline.personBoxes.isEmpty
                              ? "Person: none" : "Person: \(pipeline.personBoxes.count) detected",
                              systemImage: "person.fill")
                            .foregroundStyle(pipeline.personBoxes.isEmpty ? Color.secondary : Color.green)
                        Label(String(format: "Sound %.0f dB", pipeline.soundDB.isFinite ? pipeline.soundDB : -160),
                              systemImage: "speaker.wave.2")
                    }
                    .font(.callout.monospacedDigit())
                    Text("Detections keep running with the display asleep — the screen is not needed for recording.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Camera and mic are off while disarmed — nothing is analyzed and no sensor power is drawn.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Events

    private var eventCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 4) {
                Text("Recent events")
                    .font(.headline)
                if feed.recent.isEmpty {
                    Text(arming.state == .armed
                         ? "Armed — listening for person, motion, and sound triggers…"
                         : "No events yet. Arm to start monitoring.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                } else {
                    ForEach(feed.recent.prefix(20)) { event in
                        EventRow(event: event)
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Passcode sheet (presented from RootView on disarm)

struct PasscodeSheet: View {
    @Binding var entry: String
    @ObservedObject private var arming = ArmingController.shared
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 16) {
            Text("Enter passcode to disarm")
                .font(.headline)
            Text("Your camera passcode is checked on this Mac — it never leaves the device.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            SecureField("Camera passcode", text: $entry)
                .textFieldStyle(.roundedBorder)
                .focused($fieldFocused)
                .onSubmit(submit)
                .onChange(of: entry) { _, newValue in
                    if newValue.count == 4 { submit() } // auto-submit at 4 digits
                }
            if arming.passcodeError {
                Text("Wrong passcode — try again")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            HStack {
                Button("Cancel") {
                    arming.cancelDisarm()
                    entry = ""
                }
                .keyboardShortcut(.cancelAction)
                Button("Disarm") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(entry.count < 4)
            }
        }
        .padding(24)
        .frame(width: 320)
        .onAppear { fieldFocused = true }
    }

    private func submit() {
        arming.submitPasscode(entry)
        entry = "" // start fresh on failure too — the error explains what happened
    }
}

// MARK: - Event row (shared with RecordingsView)

struct EventRow: View {
    let event: SecurityEvent
    @StateObject private var thumbnail = LocalState<NSImage?>(nil)

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let image = thumbnail.value {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: event.kind == .sound ? "speaker.wave.2.fill" : "video.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 64, height: 36)
            .clipped()
            .cornerRadius(4)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(event.kind.label)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(color)
                    if let segment = event.segment {
                        Text(segment)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(event.timestamp.formatted(date: .abbreviated, time: .standard))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
            Text(Self.scoreDescription(event))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .onAppear { loadThumbnail() }
    }

    private var color: Color {
        switch event.kind {
        case .person: return .green
        case .motion: return .orange
        case .sound: return .blue
        }
    }

    static func scoreDescription(_ event: SecurityEvent) -> String {
        switch event.kind {
        case .motion: return String(format: "%.1f%%", event.score)
        case .person: return String(format: "%.0f%% conf", event.score * 100)
        case .sound: return String(format: "%.0f dB", event.score.isFinite ? event.score : -160)
        }
    }

    private func loadThumbnail() {
        guard let relativePath = event.thumbnail, thumbnail.value == nil else { return }
        let url = RecordingStore.shared.root.appendingPathComponent(relativePath)
        if let image = NSImage(contentsOf: url) {
            DispatchQueue.main.async { thumbnail.value = image }
        }
    }
}
