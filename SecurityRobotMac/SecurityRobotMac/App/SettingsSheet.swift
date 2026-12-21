import SwiftUI

/// Settings sheet (port of the iPad `SettingsSheet`): security, detection
/// thresholds, recording mode, retention, and live status. Only reachable
/// while disarmed (the toolbar button disables itself).
struct SettingsSheet: View {
    @ObservedObject private var pipeline = CapturePipeline.shared
    @ObservedObject private var power = PowerMonitor.shared
    @ObservedObject private var arming = ArmingController.shared
    @ObservedObject private var monitor = SleepInterruptionMonitor.shared
    @StateObject private var showingChangePasscode = LocalState(false)
    @StateObject private var showingPushSetup = LocalState(false)
    @StateObject private var confirmDelete = LocalState(false)

    var body: some View {
        NavigationStack {
            Form {
                detectionSection
                nightSection
                armingSection
                alarmSection
                recordingSection
                sleepPushSection
                securitySection
                statusSection
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(width: 460, height: 560)
        .sheet(isPresented: showingChangePasscode.binding) { ChangePasscodeSheet() }
        .sheet(isPresented: showingPushSetup.binding) { PushSetupSheet() }
    }

    @Environment(\.dismiss) private var dismiss

    // MARK: Detection

    private var detectionSection: some View {
        Section("Detection") {
            HStack {
                Text("Sound threshold")
                Spacer()
                Text(String(format: "%.0f dB", RecordingStore.shared.soundThresholdDB))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(
                get: { RecordingStore.shared.soundThresholdDB },
                set: { RecordingStore.shared.soundThresholdDB = $0 }
            ), in: -60...(-10), step: 1)

            HStack {
                Text("Motion threshold")
                Spacer()
                Text(String(format: "%.1f%%", RecordingStore.shared.motionThresholdPercent))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(
                get: { RecordingStore.shared.motionThresholdPercent },
                set: { RecordingStore.shared.motionThresholdPercent = $0 }
            ), in: 0.5...10, step: 0.5)

            HStack {
                Text("Person confidence")
                Spacer()
                Text(String(format: "%.0f%%", RecordingStore.shared.personConfidence * 100))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(
                get: { RecordingStore.shared.personConfidence },
                set: { RecordingStore.shared.personConfidence = $0 }
            ), in: 0.3...0.9, step: 0.05)

            Picker("Clip length", selection: Binding(
                get: { Int(RecordingStore.shared.clipDuration) },
                set: { RecordingStore.shared.clipDuration = Double($0) }
            )) {
                Text("30 s").tag(30)
                Text("60 s").tag(60)
                Text("120 s").tag(120)
            }
        }
    }

    // MARK: Night capture

    /// IR night capture: opt-in because it requires an external 850 nm
    /// illuminator — the Mac camera's fixed filter passes 850 nm dimly and
    /// blocks the covert 940 nm band almost entirely. Settings are only
    /// reachable while disarmed, so changes apply at the next arm; the live
    /// night-check diagnosis runs on the Status tab while armed.
    private var nightSection: some View {
        Section("Night capture (IR)") {
            Toggle("Infrared night capture", isOn: Binding(
                get: { RecordingStore.shared.irNightMode },
                set: { newValue in
                    RecordingStore.shared.irNightMode = newValue
                    if newValue { AlarmController.shared.requestAuthorization() }
                }))

            Text("For monitoring a driveway or yard at night with an external 850 nm infrared LED illuminator aimed at the scene. While armed, auto white balance is frozen and frames are recorded as brightened grayscale with adaptive digital gain — event photos and phone pushes included. The more IR light reaches the driveway, the cleaner the picture: aim the illuminator off the camera axis so the near edge doesn't blow out.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("While armed, the Status tab shows a live night check that verifies your illuminator setup and its scene-brightness reading — use it to aim the light. Takes effect the next time you arm; a notification confirms when night capture is on.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Arming

    private var armingSection: some View {
        Section("Arming") {
            Picker("Grace before armed", selection: Binding(
                get: { arming.countdownSeconds },
                set: { arming.countdownSeconds = $0 }
            )) {
                Text("5 s").tag(5)
                Text("30 s").tag(30)
                Text("60 s").tag(60)
            }
            Text("Pressing Arm waits this long before the camera and mic turn on — time to leave the room. Cancel any time during the countdown.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Alarm

    private var alarmSection: some View {
        Section("Alarm") {
            Toggle("Notify if not disabled with passcode", isOn: Binding(
                get: { AlarmController.shared.enabled },
                set: { AlarmController.shared.enabled = $0 }
            ))
            Picker("Grace period before notification", selection: Binding(
                get: { AlarmController.shared.graceSeconds },
                set: { AlarmController.shared.graceSeconds = $0 }
            )) {
                Text("10 s").tag(10)
                Text("30 s").tag(30)
                Text("60 s").tag(60)
            }
            Text("Like a home alarm: while armed, a person/motion/sound trigger starts a countdown with a passcode banner. Enter the passcode to cancel; otherwise a notification with a photo of the moment is sent, and repeats on a cooldown until you disarm.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Recording

    private var recordingSection: some View {
        Section("Recording") {
            Picker("Mode", selection: Binding(
                get: { RecordingStore.shared.recordMode },
                set: { RecordingStore.shared.recordMode = $0 }
            )) {
                ForEach(RecordingStore.RecordMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Picker("Continuous segment length", selection: Binding(
                get: { RecordingStore.shared.segmentSeconds },
                set: { RecordingStore.shared.segmentSeconds = $0 }
            )) {
                Text("5 min").tag(300)
                Text("15 min").tag(900)
                Text("30 min").tag(1800)
                Text("60 min").tag(3600)
            }

            Picker("Retention", selection: Binding(
                get: { RecordingStore.shared.retentionBytes },
                set: { newValue in
                    RecordingStore.shared.retentionBytes = newValue
                    RecordingStore.shared.prune()
                }
            )) {
                Text("1 GB").tag(Int64(1_000_000_000))
                Text("2 GB").tag(Int64(2_000_000_000))
                Text("5 GB").tag(Int64(5_000_000_000))
                Text("10 GB").tag(Int64(10_000_000_000))
            }

            Picker("Capture fps while armed", selection: Binding(
                get: { RecordingStore.shared.armedFPS },
                set: { RecordingStore.shared.armedFPS = $0 }
            )) {
                Text("1 fps — best battery").tag(1)
                Text("2 fps — default").tag(2)
                Text("5 fps — smoothest events").tag(5)
            }

            HStack {
                Text("Storage used")
                Spacer()
                Text(RecordingStore.bytesDescription(RecordingStore.shared.usedBytes()))
                    .foregroundStyle(.secondary)
            }

            Button("Delete all recordings", role: .destructive) {
                confirmDelete.value = true
            }
            .confirmationDialog("Delete all recordings?",
                                isPresented: confirmDelete.binding,
                                titleVisibility: .visible) {
                Button("Delete everything", role: .destructive) {
                    for session in RecordingStore.shared.sessions() {
                        try? FileManager.default.removeItem(at: session)
                    }
                }
            } message: {
                Text("Every session, segment, sidecar, and event log will be removed. This cannot be undone.")
            }
        }
    }

    // MARK: Sleep interruptions

    /// Cushion for the accidental power-button press while armed: an
    /// explicit system sleep can't be vetoed, so the app notifies (banner
    /// on sleep, resume banner on wake), seals the segment, and labels the
    /// timeline gap. An optional push URL extends that to a phone/device
    /// via POST — the only channel that reaches the user while the Mac is
    /// asleep, so its host is allowlisted through the armed network gate.
    private var sleepPushSection: some View {
        Section("Push notifications") {
            Button {
                showingPushSetup.value = true
            } label: {
                Label(monitor.pushURL == nil
                      ? "Set up push notifications…"
                      : "Push on — \(Self.pushStatus(monitor.pushURL)) — configure…",
                      systemImage: monitor.pushURL == nil ? "bell.slash" : "bell.badge.fill")
            }
            Text("If the armed session is interrupted by a system sleep (power button,  Sleep, lid close) you get a notification immediately and again on wake, and the gap is labeled in the Recordings browser. Push also notifies your device — setup generates a topic, shows a QR code for your phone, and sends a test push to confirm.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Send detection photos to my phone", isOn: Binding(
                get: { UserDefaults.standard.bool(forKey: PhotoPushController.enabledKey) },
                set: { UserDefaults.standard.set($0, forKey: PhotoPushController.enabledKey) }))
                .disabled(monitor.pushURL == nil)
            Text("Away mode: the moment a person is detected while armed, the first frame — timestamp and detection boxes burned in — is pushed to your phone, without waiting out the alarm grace. Repeats cool down like alarm notifications. Photos go to your push topic, so set up push above first; for full privacy, point the endpoint at your own ntfy server. Off by default.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private static func pushStatus(_ urlString: String?) -> String {
        guard let urlString, let url = URL(string: urlString) else { return "off" }
        return "\(url.host ?? "") · \(url.lastPathComponent.prefix(10))…"
    }

    // MARK: Security

    private var securitySection: some View {
        Section("Security") {
            Text("The camera passcode guards disarm and alarm cancellation. It's checked locally — nothing leaves this Mac — and it's stored only as a salted hash, never as readable digits.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if arming.passcodeIsDefault {
                Label("Factory default passcode is still in use — set your own.", systemImage: "exclamationmark.shield.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Button("Change passcode…") { showingChangePasscode.value = true }

            Text("Changing it requires the current passcode, like any alarm panel. It also works while armed.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Status

    private var statusSection: some View {
        Section("Live status") {
            HStack {
                Text("Recording")
                Spacer()
                Text(pipeline.isRecording ? pipeline.currentSegmentName : "—")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text("Frames written")
                Spacer()
                Text("\(pipeline.framesWritten)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text("Motion")
                Spacer()
                Text(String(format: "%.1f%%", pipeline.motionPercent))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text("Sound level")
                Spacer()
                Text(String(format: "%.0f dB", pipeline.soundDB.isFinite ? pipeline.soundDB : -160))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if power.hasBattery {
                HStack {
                    Text("Battery")
                    Spacer()
                    Text("\(power.displayLevel)%\(power.isCharging ? " · charging" : "")")
                        .foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .top) {
                Text("Armed profile")
                Spacer()
                Text("Camera + mic capture while armed, clips/segments recorded, idle system sleep prevented, this app's networking gated. No live preview — the display may sleep and recording continues.")
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(.secondary)
            }
            Text("While disarmed the camera and mic are completely off. Recordings are stored in Application Support → SecurityRobotMac → Recordings.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
