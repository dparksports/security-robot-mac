import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os

/// Camera + mic capture pipeline: throttled-fps preview, HEVC segmented
/// writer with burned-in timestamps, motion/person/sound detection,
/// event-triggered clips, and the stall watchdog (ports of the iPad
/// `CapturePipeline` and the CLI security recorder `timelapse_security`).
///
/// Recording modes (per armed session, from `RecordingStore.RecordMode`):
/// - `.events`: camera runs, clips are recorded on person/motion/sound
///   triggers and extend while the trigger keeps firing (capped at 5 min).
/// - `.continuous`: rotating segments like the iPad recorder.
/// - `.monitor`: detections only, nothing is written.
///
/// Threading: @Published properties are updated on the main queue; session
/// configuration happens on `sessionQueue`; video buffers on `videoQueue`;
/// audio buffers on `audioQueue`; signing/hashing on `integrityQueue`. All
/// `AVAssetWriter` state mutations and cross-queue input access are guarded
/// by `writerLock`.
final class CapturePipeline: NSObject, ObservableObject {
    static let shared = CapturePipeline()

    /// Max total clip length in events mode (trigger extensions included).
    static let maxClipSeconds: TimeInterval = 300

    // MARK: Published status (main queue)
    @Published private(set) var permissionGranted = false
    @Published private(set) var cameraAvailable = false
    @Published private(set) var micAvailable = false
    @Published private(set) var targetFPS: Int32 = 15
    @Published private(set) var isRecording = false
    @Published private(set) var framesWritten = 0
    @Published private(set) var currentSegmentName = "—"
    @Published private(set) var lastFrameAt: Date?
    @Published private(set) var motionPercent: Double = 0
    @Published private(set) var personBoxes: [CGRect] = []
    @Published private(set) var soundDB: Double = Double(SoundMeter.silence)
    @Published private(set) var armed = false

    // IR night capture (see IRNight.swift) — badge on the Status tab plus
    // the live scene readout and night-check diagnosis while armed.
    @Published private(set) var irNightActive = false
    @Published private(set) var irSceneBrightness: Double = 0 // % of raw luma
    @Published private(set) var irNightCheck: IRNightCheck?

    let session = AVCaptureSession()

    // MARK: Queues and non-UI state
    private let sessionQueue = DispatchQueue(label: "com.dparksports.SecurityRobotMac.session")
    private let videoQueue = DispatchQueue(label: "com.dparksports.SecurityRobotMac.video")
    private let audioQueue = DispatchQueue(label: "com.dparksports.SecurityRobotMac.audio")
    private let integrityQueue = DispatchQueue(label: "com.dparksports.SecurityRobotMac.integrity", qos: .utility)

    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let motionDetector = MotionDetector()
    private let personDetector = PersonDetector()
    private let writerLock = NSLock()
    private var observers: [NSObjectProtocol] = []

    private var videoDeviceInput: AVCaptureDeviceInput?
    private var audioDeviceInput: AVCaptureDeviceInput?
    private var activeFPS: Int32 = 15
    private var writer: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var segmentURL: URL?

    private var segmentStartPTS = CMTime.invalid
    private var firstAppendedPTS = CMTime.invalid
    private var lastAppendedPTS = CMTime.invalid
    private var segmentStartWallClock: Date?
    private var framesThisSegment = 0
    private var lastAppendedWallClock: Date?

    // IR night capture state (video queue only; set from the session queue
    // via async blocks in applyNightCaptureSettings)
    private var nightTonemapWanted = false
    private var nightGainInitialized = false
    private var nightDigitalGain: Float = 1
    private var lastNightGainAt = Date.distantPast

    /// Continuous-mode request (video queue). Events mode toggles clipWanted.
    private var continuousWanted = false
    /// Events-mode clip lifecycle (video queue).
    private var clipOpen = false
    private var clipStart: Date?
    private var clipDeadline: Date?

    // Trigger state
    private var consecutiveMotionFrames = 0
    private var personStreak = 0
    private var lastPersonAt: Date?
    private var consecutiveLoudBuffers = 0
    private var lastMeterPublish = Date.distantPast
    private let triggerLock = NSLock()
    private var pendingSoundTrigger = false

    // Permission handshake (both requests must resolve before arming can start the session)
    private var pendingPermissions = 2
    private var cameraPermissionGranted = false
    private var micPermissionGranted = false
    /// The session is built lazily on the first arm — while disarmed the
    /// camera and mic stay completely off (battery: no sensor or encoder draw).
    private var sessionConfigured = false

    // Watchdog state
    private var watchdog: DispatchSourceTimer?
    private var lastBufferDate = Date()

    // Manifest for the current armed session (nil when disarmed)
    private(set) var manifest: ManifestWriter?

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    private override init() {
        super.init()
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)

        // 16-bit LE mono PCM so the SoundMeter's Int16 RMS math is valid and
        // the AAC writer settings match exactly.
        audioOutput.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        audioOutput.setSampleBufferDelegate(self, queue: audioQueue)

        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self else { return }
            DispatchQueue.main.async {
                if granted { self.permissionGranted = true }
            }
            if !granted {
                Logger.capture.error("Camera permission denied")
            }
            self.cameraPermissionGranted = granted
            self.resolvePermissions()
        }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            guard let self else { return }
            if !granted {
                Logger.capture.error("Microphone permission denied — sound detection disabled")
            }
            self.micPermissionGranted = granted
            self.resolvePermissions()
        }
    }

    private func resolvePermissions() {
        // No session work here — the camera stays off until armed (battery).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.permissionGranted = self.cameraPermissionGranted
        }
    }

    // MARK: Configuration

    /// Runs on sessionQueue after both permission requests resolve.
    private func buildSession(hasCameraPermission: Bool, hasMicPermission: Bool) {
        session.beginConfiguration()
        if !session.canSetSessionPreset(.hd1280x720) {
            session.sessionPreset = .high
        } else {
            session.sessionPreset = .hd1280x720
        }

        if hasCameraPermission,
           let device = AVCaptureDevice.default(for: .video),
           let input = try? AVCaptureDeviceInput(device: device),
           session.canAddInput(input) {
            session.addInput(input)
            videoDeviceInput = input
        } else {
            Logger.capture.error("No camera available")
        }

        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        } else {
            Logger.capture.error("Cannot add video output to session")
        }

        if hasMicPermission,
           let mic = AVCaptureDevice.default(for: .audio),
           let micInput = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micInput) {
            session.addInput(micInput)
            audioDeviceInput = micInput
            if session.canAddOutput(audioOutput) {
                session.addOutput(audioOutput)
            }
        } else {
            Logger.capture.warning("Mic unavailable — running without sound detection")
        }

        session.commitConfiguration()
        session.startRunning()
        sessionConfigured = true

        DispatchQueue.main.async {
            self.cameraAvailable = self.videoDeviceInput != nil
            self.micAvailable = self.audioDeviceInput != nil
        }
        applyFrameDuration(activeFPS)
        applyNightCaptureSettings(RecordingStore.shared.irNightMode)
        startWatchdog()
        Logger.capture.info("Capture session running (\(self.activeFPS) fps target)")
    }

    /// Hardware fps throttle. macOS throws an (Swift-uncatchable) ObjC
    /// NSException from `activeVideoMin/MaxFrameDuration` when the duration
    /// isn't supported by the active format — so validate against the
    /// format's supported frame-rate ranges first and skip when out of
    /// range. Either way, the software rate-limit gate in `captureOutput`
    /// enforces the fps.
    private func applyFrameDuration(_ fps: Int32) {
        guard let device = videoDeviceInput?.device else { return }
        let targetFPS = Double(max(fps, 1))
        let supported = device.activeFormat.videoSupportedFrameRateRanges
        let inRange = supported.contains { range in
            targetFPS >= range.minFrameRate - 0.01 && targetFPS <= range.maxFrameRate + 0.01
        }
        guard inRange else {
            let ranges = supported.map {
                String(format: "%.0f–%.0f", $0.minFrameRate, $0.maxFrameRate)
            }.joined(separator: ", ")
            Logger.capture.info("Hardware fps throttle skipped: \(targetFPS, format: .fixed(precision: 0)) fps outside format ranges [\(ranges, privacy: .public)] — software gate enforces it")
            return
        }
        let duration = CMTime(value: 1, timescale: Int32(max(fps, 1)))
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
        } catch {
            Logger.capture.warning("Frame-rate config failed (software gate handles it): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Main thread only.
    func setTargetFPS(_ fps: Int32) {
        targetFPS = fps
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.activeFPS = fps
            self.applyFrameDuration(fps)
            Logger.capture.info("Target FPS set to \(fps)")
        }
    }

    // MARK: IR night capture

    /// Max digital gain the tonemap may apply to reach the target brightness.
    /// Above this the night scene is genuinely under-illuminated and the
    /// night check tells the user to add IR power instead of amplifying
    /// noise forever.
    static let maxNightGain: Float = 8

    /// Applies (or restores) the camera-side night settings. Runs on the
    /// session queue; arming paths pass `RecordingStore.shared.irNightMode`,
    /// disarm always passes false so daylight sessions aren't stuck with the
    /// night modes. macOS has no custom-exposure API (the duration/ISO APIs
    /// are iOS-only), so exposure stays on the camera's automatic AE and the
    /// dark-scene compensation is the software tonemap's adaptive gain. The
    /// one hardware change: freeze white balance — AWB hunts on infrared's
    /// false colors, making recorded clips pulse green/purple.
    private func applyNightCaptureSettings(_ wanted: Bool) {
        guard let device = videoDeviceInput?.device else { return }
        if wanted {
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isWhiteBalanceModeSupported(.locked) {
                    device.whiteBalanceMode = .locked
                } else {
                    Logger.capture.warning("IR night capture: locked white balance unsupported — AWB stays")
                }
            } catch {
                Logger.capture.error("IR night capture config failed: \(error.localizedDescription, privacy: .public)")
                videoQueue.async { self.nightTonemapWanted = false }
                return
            }
        } else {
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
            } catch {
                Logger.capture.warning("White balance restore failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        videoQueue.async {
            self.nightTonemapWanted = wanted
            self.nightGainInitialized = false
            if !wanted { self.lastNightGainAt = .distantPast }
        }
        Logger.capture.info("IR night capture \(wanted ? "applied" : "off — auto white balance restored")")
    }

    // MARK: Arming (main thread, called by ArmingController)

    func beginArmedSession() {
        let dir = RecordingStore.shared.beginSession()
        EventRecorder.shared.begin(session: dir)
        EventFeed.shared.reset()
        armed = true
        framesWritten = 0

        let mode = RecordingStore.shared.recordMode
        let newManifest = ManifestWriter(session: dir)
        manifest = newManifest
        newManifest.appendHeader(mode: mode)

        setTargetFPS(Int32(RecordingStore.shared.armedFPS))

        // IR night capture: badge + "enabled" notification fire at arm time
        // so the user always knows grayscale IR recording is on; the device
        // config happens on the session queue below.
        let nightWanted = RecordingStore.shared.irNightMode && cameraPermissionGranted
        irNightActive = nightWanted
        if nightWanted {
            IRNightNotifier.notifyEnabled()
            Logger.capture.info("Armed session starts with IR night capture")
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.sessionConfigured {
                self.session.startRunning()
                self.applyFrameDuration(self.activeFPS)
                self.applyNightCaptureSettings(RecordingStore.shared.irNightMode)
                Logger.capture.info("Capture session resumed (\(self.activeFPS) fps)")
            } else {
                self.buildSession(hasCameraPermission: self.cameraPermissionGranted,
                                  hasMicPermission: self.micPermissionGranted)
            }
        }

        videoQueue.async { [weak self] in
            guard let self else { return }
            self.continuousWanted = (mode == .continuous)
            self.clipOpen = false
            self.clipDeadline = nil
        }
        RecordingStore.shared.prune()
    }

    func endArmedSession() {
        armed = false
        isRecording = false
        currentSegmentName = "—"
        personBoxes = []
        irNightActive = false
        irSceneBrightness = 0
        irNightCheck = nil

        videoQueue.async { [weak self] in
            guard let self else { return }
            self.continuousWanted = false
            self.clipOpen = false
            self.clipDeadline = nil
            self.finishCurrentSegment(closingSession: true)
        }

        // Battery: while disarmed the camera and mic are completely off.
        // The configured session is kept around for a fast re-arm.
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.stopRunning()
            self.applyNightCaptureSettings(false)
            DispatchQueue.main.async {
                self.cameraAvailable = false
            }
            Logger.capture.info("Capture session stopped (disarmed — camera + mic off)")
        }
    }

    // MARK: System-sleep cushion (main thread, from SleepInterruptionMonitor)

    /// macOS is about to sleep (power button /  Sleep / lid close) — a
    /// demand the app cannot veto. Seal the open segment so pre-sleep
    /// footage is valid on disk, and record a `sleep` line in the manifest
    /// so the Recordings browser can label the resulting gap. Recording
    /// resumes in a fresh segment after wake.
    func sealForSystemSleep(at date: Date) {
        videoQueue.async { [weak self] in
            guard let self, self.segmentURL != nil else { return }
            self.finishCurrentSegment(closingSession: false)
            Logger.capture.info("Segment sealed for system sleep")
        }
        manifest?.appendSleepInterruption(at: date)
    }

    /// Back from sleep: restart the session right away instead of waiting
    /// for the stall watchdog's next tick. Frames only flow again once the
    /// Mac is unlocked; the next delivered frame opens a fresh segment
    /// (continuous mode).
    func resumeAfterSystemSleep() {
        guard armed else { return }
        sessionQueue.async { [weak self] in
            guard let self, self.sessionConfigured else { return }
            self.session.stopRunning()
            self.session.startRunning()
            Logger.capture.info("Capture session restarted after wake")
        }
    }

    /// Final cleanup on app termination: waits (bounded) for the last segment
    /// to finalize, sign, and close the manifest. Called from the main thread.
    func finishEverythingSync(timeout: TimeInterval = 8) {
        let semaphore = DispatchSemaphore(value: 0)
        videoQueue.async { [weak self] in
            guard let self else { semaphore.signal(); return }
            self.continuousWanted = false
            self.clipOpen = false
            self.clipDeadline = nil
            self.finishCurrentSegment(closingSession: true, completion: { semaphore.signal() })
        }
        _ = semaphore.wait(timeout: .now() + timeout)
    }

    // MARK: Segments (video queue; writerLock guards cross-queue access)

    private func beginSegment(at pts: CMTime) {
        guard let url = RecordingStore.shared.newSegmentURL() else { return }
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else {
            Logger.capture.error("Cannot create segment writer at \(url.path, privacy: .public)")
            return
        }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: 1280,
            AVVideoHeightKey: 720,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_000_000
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoInput.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 1280,
                kCVPixelBufferHeightKey as String: 720
            ]
        )
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000
        ])
        audioInput.expectsMediaDataInRealTime = true
        writer.add(videoInput)
        writer.add(audioInput)
        guard writer.startWriting() else {
            Logger.capture.error("startWriting failed: \(writer.error?.localizedDescription ?? "unknown", privacy: .public)")
            return
        }
        writer.startSession(atSourceTime: pts)

        writerLock.lock()
        self.writer = writer
        self.videoWriterInput = videoInput
        self.audioWriterInput = audioInput
        self.adaptor = adaptor
        self.segmentURL = url
        self.segmentStartPTS = pts
        self.segmentStartWallClock = Date()
        self.framesThisSegment = 0
        self.firstAppendedPTS = .invalid
        self.lastAppendedPTS = .invalid
        writerLock.unlock()

        let name = url.lastPathComponent
        DispatchQueue.main.async { self.currentSegmentName = name }
        Logger.capture.info("Segment started: \(name, privacy: .public)")
    }

    private func finishCurrentSegment(closingSession: Bool, completion: (() -> Void)? = nil) {
        writerLock.lock()
        guard let writer, let url = segmentURL else {
            writerLock.unlock()
            // No segment was active — still close the session bookkeeping.
            if closingSession { closeSessionBookkeeping() }
            completion?()
            return
        }
        let videoInput = videoWriterInput
        let audioInput = audioWriterInput
        let frames = framesThisSegment
        let captureFPS = Double(activeFPS)
        let startWall = segmentStartWallClock ?? Date()
        let firstPTS = firstAppendedPTS
        let lastPTS = lastAppendedPTS

        segmentURL = nil
        self.writer = nil
        videoWriterInput = nil
        audioWriterInput = nil
        adaptor = nil
        segmentStartPTS = .invalid
        segmentStartWallClock = nil
        framesThisSegment = 0
        firstAppendedPTS = .invalid
        lastAppendedPTS = .invalid
        clipStart = nil
        clipDeadline = nil
        clipOpen = false
        writerLock.unlock()

        videoInput?.markAsFinished()
        audioInput?.markAsFinished()

        writer.finishWriting { [weak self] in
            guard let self else { return }
            if writer.status == .failed {
                Logger.capture.error("Segment failed: \(writer.error?.localizedDescription ?? "unknown", privacy: .public)")
                try? FileManager.default.removeItem(at: url)
            }
            DispatchQueue.main.async { self.currentSegmentName = "—" }
            self.integrityQueue.async {
                if writer.status != .failed {
                    IntegrityService.signSegment(
                        at: url,
                        frames: frames,
                        startWallClock: startWall,
                        endWallClock: Date(),
                        firstPTS: firstPTS,
                        lastPTS: lastPTS,
                        captureFPS: captureFPS,
                        manifest: self.manifest
                    )
                }
                if closingSession { self.closeSessionBookkeeping() }
                completion?()
            }
            RecordingStore.shared.prune()
        }
    }

    /// Queue-agnostic: ends the event recorder, releases the session folder,
    /// and closes the manifest. Call on the integrity queue.
    private func closeSessionBookkeeping() {
        EventRecorder.shared.end()
        RecordingStore.shared.endSession()
        manifest?.close()
        manifest = nil
        DispatchQueue.main.async { self.isRecording = false }
    }

    // MARK: Trigger handling (video queue)

    private func handleTrigger(kind: SecurityEvent.Kind, score: Double,
                               pixelBuffer: CVPixelBuffer, now: Date,
                               personRects: [CGRect] = []) {
        // Event with segment mapping for playback seek
        writerLock.lock()
        let segName = segmentURL?.lastPathComponent
        let segStart = segmentStartWallClock
        writerLock.unlock()
        let offset = (segName != nil && segStart != nil) ? now.timeIntervalSince(segStart!) : nil

        let event = SecurityEvent(kind: kind, score: score, timestamp: now,
                                  segment: segName, offsetSeconds: offset)
        EventFeed.shared.publish(event, pixelBuffer: pixelBuffer)

        // Home-alarm flow: grace countdown with PIN gate, then a
        // notification with a photo unless cancelled.
        AlarmController.shared.trigger(AlarmPayload(kind: kind, score: score,
                                                    timestamp: now, pixelBuffer: pixelBuffer))

        // Away mode: the first frame of a person event goes straight to the
        // phone as a photo push, without waiting out the PIN grace. Off
        // unless enabled in Settings; the controller cools down repeats.
        if kind == .person {
            PhotoPushController.shared.pushFirstFrame(
                AlarmPayload(kind: kind, score: score, timestamp: now,
                             pixelBuffer: pixelBuffer),
                personRects: personRects)
        }

        // Clip control — events mode only
        guard armed, RecordingStore.shared.recordMode == .events else { return }
        writerLock.lock()
        if segmentURL != nil, clipStart != nil {
            // Extend, capped at maxClipSeconds total.
            let extend = min(now + RecordingStore.shared.clipDuration, clipStart! + Self.maxClipSeconds)
            clipDeadline = max(clipDeadline ?? extend, extend)
        } else if segmentURL == nil {
            clipOpen = true
            clipStart = now
            clipDeadline = now + RecordingStore.shared.clipDuration
        }
        writerLock.unlock()
    }

    private func setPendingSoundTrigger(_ value: Bool) {
        triggerLock.lock()
        pendingSoundTrigger = value
        triggerLock.unlock()
    }

    private func takePendingSoundTrigger() -> Bool {
        triggerLock.lock()
        defer { triggerLock.unlock() }
        let value = pendingSoundTrigger
        pendingSoundTrigger = false
        return value
    }

    // MARK: Stall watchdog (port of the Mac sleep-stall watchdog)

    private func startWatchdog() {
        sessionQueue.async { [weak self] in
            guard let self, self.watchdog == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.sessionQueue)
            timer.schedule(deadline: .now() + 15, repeating: 10, leeway: .seconds(8))
            timer.setEventHandler { [weak self] in
                self?.checkForStall()
            }
            timer.resume()
            self.watchdog = timer
        }
    }

    private func checkForStall() {
        guard armed, cameraAvailable else { return }
        let idle = Date().timeIntervalSince(lastBufferDate)
        guard idle > 12 else { return }
        Logger.capture.error("Stall detected: \(Int(idle))s without frames — restarting session")
        session.stopRunning()
        session.startRunning()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }
}

// MARK: - Sample buffer handling

extension CapturePipeline: AVCaptureVideoDataOutputSampleBufferDelegate,
                            AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output === videoOutput {
            handleVideo(sampleBuffer)
        } else if output === audioOutput {
            handleAudio(sampleBuffer)
        }
    }

    // MARK: Video (video queue)

    private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        lastBufferDate = Date()

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let now = Date()

        // Motion score (cheap, once per delivered frame)
        let motion = motionDetector.score(for: pixelBuffer)
        let motionPct = (motion * 100).rounded()

        // Person detection (~1 Hz, nil when skipped)
        var personRects: [CGRect] = []
        var personConfidence: Double = 0
        if let detections = personDetector.detect(in: pixelBuffer, at: now) {
            personRects = detections.map { $0.rect }
            personConfidence = detections.map { $0.confidence }.max() ?? 0
            DispatchQueue.main.async { self.personBoxes = personRects }
        }

        DispatchQueue.main.async {
            self.motionPercent = motionPct
            self.lastFrameAt = now
        }

        // Trigger evaluation (only armed sessions produce events/clips)
        var triggeredKind: SecurityEvent.Kind?
        var triggeredScore: Double = 0

        if armed {
            let motionThreshold = RecordingStore.shared.motionThresholdPercent
            if motionPct >= motionThreshold {
                consecutiveMotionFrames += 1
            } else {
                consecutiveMotionFrames = 0
            }
            if consecutiveMotionFrames >= 2 {
                consecutiveMotionFrames = 0
                triggeredKind = .motion
                triggeredScore = motionPct
            }

            if !personRects.isEmpty {
                if let last = lastPersonAt, now.timeIntervalSince(last) <= 3 {
                    personStreak += 1
                } else {
                    personStreak = 1
                }
                lastPersonAt = now
                if personStreak >= 2, triggeredKind == nil {
                    personStreak = 0
                    triggeredKind = .person
                    triggeredScore = personConfidence
                }
            }

            if triggeredKind == nil, takePendingSoundTrigger() {
                triggeredKind = .sound
                triggeredScore = soundDB
            }
        }

        // IR night capture: the gain loop samples and the tonemap runs after
        // detection, so trigger math is unaffected; everything downstream —
        // event thumbnails, alarm/push photos, the encoder — sees the
        // brightened grayscale version.
        if nightTonemapWanted {
            updateNightGainIfNeeded(on: pixelBuffer, now: now)
            IRTonemap.apply(to: pixelBuffer, gain: nightDigitalGain)
        }

        if let kind = triggeredKind {
            handleTrigger(kind: kind, score: triggeredScore,
                          pixelBuffer: pixelBuffer, now: now,
                          personRects: kind == .person ? personRects : [])
        }

        // Rotation: events-mode clip deadline, or PTS-age in continuous mode
        writerLock.lock()
        let hasSegment = segmentURL != nil
        let deadline = clipDeadline
        let segStartPTS = segmentStartPTS
        writerLock.unlock()

        if hasSegment {
            var shouldFinish = false
            if deadline != nil {
                shouldFinish = now >= deadline!
            } else if segStartPTS.isValid {
                shouldFinish = CMTimeGetSeconds(CMTimeSubtract(pts, segStartPTS))
                    >= Double(RecordingStore.shared.segmentSeconds)
            }
            if shouldFinish {
                finishCurrentSegment(closingSession: false)
            }
        }

        // Open a segment when needed
        if segmentURL == nil && (clipOpen || continuousWanted) {
            beginSegment(at: pts)
        }

        guard let input = videoWriterInput, let adaptor,
              let writer, writer.status == .writing,
              input.isReadyForMoreMediaData else { return }

        // Burn-in before encode (recorded pixels only; preview is unannotated)
        PixelBufferAnnotator.draw(Self.timestampFormatter.string(from: now), on: pixelBuffer)

        // Software rate-limit on top of the hardware throttle
        if lastAppendedPTS.isValid {
            let elapsed = CMTimeSubtract(pts, lastAppendedPTS)
            let gate = CMTime(value: 850, timescale: 1000 * max(activeFPS, 1))
            if CMTimeCompare(elapsed, gate) < 0 { return }
        }

        if adaptor.append(pixelBuffer, withPresentationTime: pts) {
            writerLock.lock()
            lastAppendedPTS = pts
            if !firstAppendedPTS.isValid { firstAppendedPTS = pts }
            framesThisSegment += 1
            writerLock.unlock()
            DispatchQueue.main.async {
                self.framesWritten += 1
                if !self.isRecording { self.isRecording = true }
            }
        } else {
            Logger.capture.error("Append failed (writer status \(writer.status.rawValue)); rotating segment")
            finishCurrentSegment(closingSession: false)
            if clipOpen || continuousWanted {
                beginSegment(at: pts)
            }
        }
    }

    // MARK: IR night gain loop (video queue)

    /// Target raw-frame luma the adaptive gain steers the tonemap toward —
    /// the level that grades "ok" in the night check.
    private static let nightTargetLuma: Float = 115

    /// At most every 0.5 s, read the raw frame's luminance and step the
    /// tonemap's digital gain toward the target — up when the scene is dark
    /// (bounded at maxNightGain so pure noise isn't amplified forever), back
    /// to 1 when it saturates (headlights, the illuminator too close).
    /// macOS's AE keeps hardware exposure; this loop is the software
    /// exposure compensation on top. Steps are bounded ×1.3 per tick so the
    /// image never pumps visibly. Also publishes the Status tab's scene
    /// brightness + night-check diagnosis.
    private func updateNightGainIfNeeded(on pixelBuffer: CVPixelBuffer, now: Date) {
        if !nightGainInitialized {
            nightGainInitialized = true
            nightDigitalGain = 1
        }
        guard now.timeIntervalSince(lastNightGainAt) >= 0.5 else { return }
        lastNightGainAt = now

        let stats = IRTonemap.sampleStats(of: pixelBuffer)
        DispatchQueue.main.async {
            self.irSceneBrightness = (stats.meanLuma / 255 * 100).rounded()
            self.irNightCheck = IRNightCheck.grade(meanLuma: stats.meanLuma,
                                                   saturatedFraction: stats.saturatedFraction)
        }

        let desired: Float
        if stats.saturatedFraction > 0.05 {
            desired = 1 // scene already blown out — don't amplify
        } else if stats.meanLuma > 0.5 {
            desired = min(Self.maxNightGain,
                          max(1, Self.nightTargetLuma / Float(stats.meanLuma)))
        } else {
            desired = Self.maxNightGain // effectively nothing on the sensor
        }
        if desired > nightDigitalGain {
            nightDigitalGain = min(desired, nightDigitalGain * 1.3)
        } else if desired < nightDigitalGain {
            nightDigitalGain = max(desired, nightDigitalGain / 1.3)
        }
    }

    // MARK: Audio (audio queue)

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        let level = Double(SoundMeter.level(for: sampleBuffer))

        // Publish meter at ~4 Hz to keep the main queue cheap
        if abs(level - soundDB) > 1.5 || Date().timeIntervalSince(lastMeterPublish) > 0.25 {
            lastMeterPublish = Date()
            DispatchQueue.main.async { self.soundDB = level }
        }

        // Route into the active segment's audio track (identity guard is
        // trivial here — a single audio output feeds this delegate).
        writerLock.lock()
        let input = audioWriterInput
        let currentWriter = writer
        writerLock.unlock()
        if let input, let currentWriter, currentWriter.status == .writing,
           input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
        }

        guard armed else { return }
        let threshold = RecordingStore.shared.soundThresholdDB
        if level >= threshold {
            consecutiveLoudBuffers += 1
        } else {
            consecutiveLoudBuffers = 0
        }
        if consecutiveLoudBuffers >= 2 {
            consecutiveLoudBuffers = 0
            setPendingSoundTrigger(true)
        }
    }
}
