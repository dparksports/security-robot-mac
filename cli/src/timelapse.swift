import AVFoundation
import AppKit
import CoreGraphics
import CoreImage
import Foundation

// Atomic flag for signal-safe shutdown
private var shouldStop: Int32 = 0

// Who asked for the stop: captured in the signal handler (async-signal-safe
// stores only), resolved to a process path later on the video queue. A pid of
// 0 means the kernel/tty delivered the signal (terminal close), 1 means
// launchd (bootout / kickstart) — both are answers, not absences.
private var stopSignal: Int32 = 0
private var stopSenderPid: pid_t = 0
private var stopSenderUid: uid_t = 0

// Audit-snapshot requests are a flag file (disarm touches snapshot_request in
// the working directory): checked every frame — a stat() per second is nothing,
// and it works no matter who asks or where the process was launched from.
let snapshotRequestPath = FileManager.default.currentDirectoryPath + "/snapshot_request"

class TimeLapseRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                         AVCaptureAudioDataOutputSampleBufferDelegate {
    private let captureSession = AVCaptureSession()
    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputURL: URL
    private let recordingDir: String
    private var frameCount: Int64 = 0
    private var segmentFrames: Int64 = 0
    private var segmentStartWall: Date?
    private let rotationSeconds: TimeInterval
    private var lastCaptureTime: Date = .distantPast
    private var lastVideoFrameTime: Date = .distantPast
    private let stallTimeout: TimeInterval = 10
    private var stallTimer: DispatchSourceTimer?
    private let captureInterval: TimeInterval
    /// Arming grace: seconds between launch and the first captured frame —
    /// time to leave home after arming without being recorded.
    private let graceSeconds: TimeInterval
    private var isRecording = false
    private var sessionStartTime: CMTime?
    private let minFreeSpace: Int64 = 5_000_000_000 // 5 GB
    private let videoQueue = DispatchQueue(label: "timelapse.video")
    private let audioQueue = DispatchQueue(label: "timelapse.audio")
    private var hasAudioDevice = false
    private var writerStarted = false
    /// Guards writer state (assetWriter / inputs / writerStarted) against the
    /// audio queue, which reads it from handleAudio while videoQueue rotates
    /// or finalizes segments.
    private let writerLock = NSLock()

    init(interval: TimeInterval = 1.0, rotationSeconds: TimeInterval = 3600, graceSeconds: TimeInterval = 30) {
        self.captureInterval = interval
        self.rotationSeconds = rotationSeconds
        self.graceSeconds = graceSeconds
        recordingDir = FileManager.default.currentDirectoryPath
        outputURL = TimeLapseRecorder.makeSegmentURL(dir: Self.segmentDirectory(root: recordingDir))
        super.init()
    }

    /// Fresh timestamped segment path. Each segment is finalized (moov atom
    /// written) every `rotationSeconds`, so a hard kill — power loss,
    /// shutdown while asleep, SIGKILL — can only leave the *current* segment
    /// unfinalized instead of the whole session.
    private static func makeSegmentURL(dir: String) -> URL {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return URL(fileURLWithPath: "\(dir)/timelapse_\(fmt.string(from: Date())).mov")
    }

    /// Segments land in recordings/<day>/ under the working directory: one folder
    /// per day, created on demand — cleanup is a folder, and the day folders
    /// mirror the viewer's per-run cards.
    fileprivate static func segmentDirectory(root: String, date: Date = Date()) -> String {
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        let dir = "\(root)/recordings/\(day.string(from: date))"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func newOutputURL() {
        // Recomputed per rotation, so segments written after midnight land in the new day
        outputURL = Self.makeSegmentURL(dir: Self.segmentDirectory(root: recordingDir))
    }

    /// The audit photo: the live frame, watermark included, next to the
    /// footage. `prefix` names the reason — "disarm" (Touch ID request) or
    /// "stop_sigterm"/"stop_sigint"/"stop_sighup"/"stop_lowdisk" for the
    /// other shutdown paths, so every stop leaves the same evidence a disarm
    /// always has: who was in the room when recording ended.
    private func saveSnapshot(from pixelBuffer: CVPixelBuffer, prefix: String = "disarm") {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let context = CIContext()
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent),
              let data = NSBitmapImageRep(cgImage: cgImage)
                  .representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
            print("Snapshot failed — could not encode the frame.")
            return
        }
        let fmt = DateFormatter("HH-mm-ss")
        let path = "\(Self.segmentDirectory(root: recordingDir))/\(prefix)_\(fmt.string(from: Date())).jpg"
        do {
            try data.write(to: URL(fileURLWithPath: path))
            print("📷 \(prefix == "disarm" ? "Disarm snapshot" : "Stop snapshot (\(prefix))") → \(path)")
            SessionJournal.log("snapshot", dayDir: Self.segmentDirectory(root: recordingDir),
                               fields: [("kind", prefix), ("file", path)])
            if prefix == "disarm" {
                SleepSupport.push("📷 Disarm snapshot saved")
            }
        } catch {
            print("Snapshot failed: \(error.localizedDescription)")
        }
    }

    /// Wall-clock stamp for lifecycle log lines — the progress counter's
    /// elapsed time drifts against the wall (throttled capture runs slightly
    /// slower than 1 frame/s), and when a timeline is being reconstructed,
    /// every line should carry the same clock as the watermark.
    private func ts() -> String {
        DateFormatter("HH:mm:ss").string(from: Date())
    }

    /// The day folder, creating it on demand — journal writes share the
    /// segment directory.
    private var journalDayDir: String {
        Self.segmentDirectory(root: recordingDir)
    }

    // Timestamp watermark (formatter shared; attributes rebuilt per frame resolution)
    private static let stampFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt
    }()
    private var stampAttrs: [NSAttributedString.Key: Any]?
    private var stampAttrsWidth = 0

    // MARK: - Setup

    private func setupCapture() {
        captureSession.sessionPreset = .high

        // Camera
        guard let camera = AVCaptureDevice.default(for: .video) else {
            print("No camera found.")
            SessionJournal.log("start_failed", dayDir: journalDayDir,
                               fields: [("why", "no_camera"), ("version", buildVersion())])
            exit(1)
        }
        do {
            let camInput = try AVCaptureDeviceInput(device: camera)
            if captureSession.canAddInput(camInput) { captureSession.addInput(camInput) }
        } catch {
            print("Camera input error: \(error)")
            SessionJournal.log("start_failed", dayDir: journalDayDir,
                               fields: [("why", "camera_input_error"), ("version", buildVersion())])
            exit(1)
        }

        let videoOutput = AVCaptureVideoDataOutput()
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if captureSession.canAddOutput(videoOutput) { captureSession.addOutput(videoOutput) }

        // Microphone
        if let mic = AVCaptureDevice.default(for: .audio) {
            do {
                let micInput = try AVCaptureDeviceInput(device: mic)
                if captureSession.canAddInput(micInput) { captureSession.addInput(micInput) }
                hasAudioDevice = true
            } catch {
                print("Mic input error: \(error) — continuing without audio")
            }

            let audioOutput = AVCaptureAudioDataOutput()
            audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
            if captureSession.canAddOutput(audioOutput) { captureSession.addOutput(audioOutput) }
        } else {
            print("No microphone found — recording video only.")
        }
    }

    private func setupWriter(width: Int, height: Int) {
        do {
            assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        } catch {
            print("Cannot create writer: \(error)"); exit(1)
        }

        // Video input
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 2_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoWriterInput!.expectsMediaDataInRealTime = true
        assetWriter!.add(videoWriterInput!)

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoWriterInput!,
            sourcePixelBufferAttributes: attrs
        )

        // Audio input — add BEFORE startWriting so the writer is properly configured
        if hasAudioDevice {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000
            ]
            audioWriterInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            audioWriterInput!.expectsMediaDataInRealTime = true
            assetWriter!.add(audioWriterInput!)
        }
    }

    // MARK: - Recording control

    func start() {
        // Session header — the first line a support investigation reads:
        // which build, which process tree, which options, which day folder.
        // Journaled at the ARMED moment, before the grace period, so the audit
        // trail says "armed at T" even though capture begins at T + grace.
        var parentName = "unknown"
        var buf = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(getppid(), &buf, UInt32(buf.count)) > 0 {
            parentName = String(cString: buf)
        }
        let args = CommandLine.arguments.joined(separator: " ")
        SessionJournal.log("session_start", dayDir: journalDayDir, fields: [
            ("version", buildVersion()),
            ("pid", String(getpid())),
            ("parent", parentName),
            ("args", args),
            ("day_dir", journalDayDir),
            ("first_segment", outputURL.path),
        ], nums: [("interval_s", Int64(captureInterval)), ("rotation_s", Int64(rotationSeconds)),
                  ("grace_s", Int64(graceSeconds))])

        // Arming grace: leave home without being filmed. The camera stays off
        // for `graceSeconds`; a disarm during the wait cancels cleanly before
        // any capture begins. The watchdog arms only after capture starts, so
        // the quiet grace window can't trip the stall restart.
        if graceSeconds > 0 {
            print("[\(ts())] 🟡 Arming grace — recording starts in \(Int(graceSeconds))s. Time to leave.")
            SessionJournal.log("grace", dayDir: journalDayDir,
                               fields: [("phase", "started")], nums: [("seconds", Int64(graceSeconds))])
            SleepSupport.push("🟡 Armed — recording starts in \(Int(graceSeconds))s. Time to leave.")
            let deadline = Date().addingTimeInterval(graceSeconds)
            while Date() < deadline {
                if OSAtomicAdd32(0, &shouldStop) != 0 {
                    print("[\(ts())] Stopped during the arming grace — nothing was recorded.")
                    journalStop(reason: "signal", detail: [("phase", "grace")])
                    SleepSupport.push("🔴 Disarmed during the grace period — nothing recorded.")
                    exit(0)
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
            SessionJournal.log("grace", dayDir: journalDayDir,
                               fields: [("phase", "ended")], nums: [("seconds", Int64(graceSeconds))])
        }

        setupCapture()
        captureSession.startRunning()
        isRecording = true
        startStallWatchdog()
        print("[\(ts())] Time-lapse started (1 frame/\(captureInterval)s + audio) → \(outputURL.path)")
        print("Segments rotate every \(Int(rotationSeconds))s: a hard kill can only lose the current segment.")
        print("Press Ctrl+C to stop and save.")
        print("Watchdog: auto-restart if no video frames for \(Int(stallTimeout))s (e.g. after sleep/wake).")
        SleepSupport.push("🟢 Armed — recording started (\(Int(rotationSeconds / 60)) min files).")
    }

    /// Resolve the captured signal sender to a human-readable description on
    /// the video queue (proc_pidpath is not async-signal-safe — fine here,
    /// where the heavy shutdown work already runs).
    private func senderDescription() -> String {
        guard stopSenderPid > 0 else {
            return "kernel/tty (pid 0 — terminal close or process group signal)"
        }
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(stopSenderPid, &buf, UInt32(buf.count))
        let path = n > 0 ? String(cString: buf) : "exited sender"
        return "pid \(stopSenderPid) uid \(stopSenderUid) (\(path))"
    }

    private func signalName() -> String {
        switch stopSignal {
        case Int32(SIGTERM): return "SIGTERM"
        case Int32(SIGINT): return "SIGINT"
        case Int32(SIGHUP): return "SIGHUP"
        default: return stopSignal == 0 ? "unknown" : "signal \(stopSignal)"
        }
    }

    /// Journal + report a stop. Every shutdown path funnels through here so
    /// the reason — and, for signals, the sender — lands in events.jsonl even
    /// when stdout is already gone.
    private func journalStop(reason: String, detail: [(String, String)] = [],
                             extraNums: [(String, Int64)] = []) {
        var fields: [(String, String)] = [("reason", reason)]
        if reason == "signal" {
            fields.append(("signal", signalName()))
            fields.append(("sender", senderDescription()))
        }
        fields.append(contentsOf: detail)
        SessionJournal.log("stop", dayDir: journalDayDir, fields: fields, nums: [
            ("frames", frameCount),
            ("uptime_s", Int64(Date().timeIntervalSince(PROCESS_START))),
        ] + extraNums)
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        stallTimer?.cancel()
        stallTimer = nil
        captureSession.stopRunning()

        finalizeWriter()
    }

    /// Marks the writer inputs finished and writes the moov atom — the step
    /// that turns header+mdat into a playable MOV. Every shutdown path goes
    /// through here: clean stop, stall watchdog, disk guard, and segment
    /// rotation. A process that dies any other way (SIGHUP before the flag
    /// is seen, SIGKILL, power loss) leaves the current segment unfinalized;
    /// rotation caps that loss at `rotationSeconds` of footage.
    @discardableResult
    private func finalizeWriter() -> Bool {
        guard let writer = assetWriter else {
            print("No writer was initialized — nothing to save.")
            return false
        }

        // Check writer status before trying to finish
        guard writer.status == .writing else {
            print("Writer is in state \(writer.status.rawValue), cannot finalize.")
            if let err = writer.error {
                print("Writer error: \(err)")
            }
            return false
        }

        videoWriterInput?.markAsFinished()
        audioWriterInput?.markAsFinished()

        let sema = DispatchSemaphore(value: 0)
        writer.finishWriting {
            sema.signal()
        }
        // Wait up to 30 seconds for finishWriting to complete
        let result = sema.wait(timeout: .now() + 30)
        if result == .timedOut {
            print("Warning: finishWriting timed out after 30 seconds.")
        }

        if writer.status == .failed {
            print("Writer failed: \(writer.error?.localizedDescription ?? "unknown error")")
            return false
        }

        if FileManager.default.fileExists(atPath: outputURL.path) {
            let size = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? Int64) ?? 0
            let mb = Double(size) / 1_000_000
            print("[\(ts())] Saved \(segmentFrames) frames → \(outputURL.path) (\(String(format: "%.1f", mb)) MB)")
        } else {
            print("[\(ts())] Warning: output file not found.")
            SessionJournal.log("finalize_missing", dayDir: journalDayDir,
                               fields: [("file", outputURL.path)])
        }
        return true
    }

    /// Close the current segment; the next delivered frame opens a fresh one.
    /// Runs on videoQueue, serialized with handleVideo, so there is no race
    /// with frame handling or stop().
    private func rotateSegment() {
        finalizeWriter()
        SessionJournal.log("rotate", dayDir: journalDayDir, fields: [
            ("file", outputURL.path),
        ], nums: [("frames", segmentFrames)])
        writerLock.lock()
        writerStarted = false
        assetWriter = nil
        videoWriterInput = nil
        audioWriterInput = nil
        adaptor = nil
        writerLock.unlock()
        sessionStartTime = nil
        segmentStartWall = nil
        segmentFrames = 0
        newOutputURL()
    }

    // MARK: - Disk space check

    private func diskSpaceOK() -> Bool {
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let free = attrs[.systemFreeSize] as? Int64 {
            if free < minFreeSpace {
                print("\nLow disk space (\(free / 1_000_000) MB). Stopping.")
                return false
            }
        }
        return true
    }

    // MARK: - Stall watchdog

    // Closing the lid forces full system sleep, which tears down the camera
    // pipeline; AVCaptureSession never resumes on its own. If no video frames
    // arrive for stallTimeout seconds, finalize the file and exit(0) so
    // run_timelapse.sh relaunches a fresh recording. The timeout must stay
    // greater than captureInterval. The process is frozen while asleep, so the
    // timer can't fire mid-sleep — it only trips on a live process whose
    // frames stopped.
    private func startStallWatchdog() {
        lastVideoFrameTime = Date() // startup grace: don't kill a slow camera start
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now() + stallTimeout, repeating: stallTimeout)
        timer.setEventHandler { [weak self] in
            self?.watchdogFired()
        }
        timer.resume()
        stallTimer = timer
    }

    private func watchdogFired() {
        // Runs on videoQueue, serialized with captureOutput(_:didOutput:from:),
        // so there is no race with frame handling or stop().
        // Signal-requested shutdown is checked here too so Ctrl+C still works
        // when the camera has stalled and captureOutput never fires.
        if OSAtomicAdd32(0, &shouldStop) != 0 {
            print("\n[\(ts())] Stopping… (\(signalName()) from \(senderDescription()))")
            journalStop(reason: "signal", detail: [("via", "watchdog")])
            SleepSupport.push("🔴 Disarmed — recording stopped.")
            stop()
            exit(0)
        }

        guard isRecording else { return }

        let gap = Date().timeIntervalSince(lastVideoFrameTime)
        if gap > stallTimeout {
            print("\n[\(ts())] No video frames for \(Int(gap))s — capture pipeline stalled (sleep/wake?).")
            print("Finalizing current file; launcher will start a fresh recording.")
            journalStop(reason: "stall", extraNums: [("gap_s", Int64(gap))])
            SleepSupport.push("⏸ Recording paused (capture stalled) — the launcher restarts it.")
            stop()
            exit(0)
        }
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard isRecording else { return }

        // Determine if this is audio or video
        if let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let mediaType = CMFormatDescriptionGetMediaType(desc)

            if mediaType == kCMMediaType_Audio {
                handleAudio(sampleBuffer)
            } else if mediaType == kCMMediaType_Video {
                handleVideo(sampleBuffer)
            }
        }
    }

    private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        // Check for signal-requested shutdown (async-signal-safe check).
        // The sender was captured by the handler; resolve it here, snapshot
        // the live frame, and journal everything — the three records that
        // answer "who stopped the recording and when" with no forensics.
        if OSAtomicAdd32(0, &shouldStop) != 0 {
            let sig = signalName()
            let from = senderDescription()
            print("\n[\(ts())] Stopping… (\(sig) from \(from))")
            if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) {
                drawTimestamp(on: pb)
                saveSnapshot(from: pb, prefix: "stop_\(sig.lowercased())")
            }
            journalStop(reason: "signal")
            self.stop()
            exit(0)
        }

        // Throttle: one frame per captureInterval
        let now = Date()
        lastVideoFrameTime = now // liveness for the stall watchdog — every frame counts
        if now.timeIntervalSince(lastCaptureTime) < captureInterval { return }
        lastCaptureTime = now

        if !diskSpaceOK() {
            print("[\(ts())] Disk guard tripped — stopping.")
            if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) {
                drawTimestamp(on: pb)
                saveSnapshot(from: pb, prefix: "stop_lowdisk")
            }
            journalStop(reason: "low_disk")
            self.stop()
            exit(0)
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        // Lazy-init writer on first video frame
        if !writerStarted {
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            setupWriter(width: w, height: h)
            sessionStartTime = pts
            assetWriter!.startWriting()
            assetWriter!.startSession(atSourceTime: pts)
            writerLock.lock()
            writerStarted = true
            segmentStartWall = Date()
            segmentFrames = 0
            writerLock.unlock()

            // Check for immediate writer failure
            if assetWriter!.status == .failed {
                print("Writer failed to start: \(assetWriter!.error?.localizedDescription ?? "unknown")")
                exit(1)
            }
        }

        // Check writer is still healthy
        guard let writer = assetWriter, writer.status == .writing else {
            if let err = assetWriter?.error {
                print("Writer error: \(err)")
            }
            return
        }

        guard let input = videoWriterInput, input.isReadyForMoreMediaData else { return }

        drawTimestamp(on: pixelBuffer)

        // A disarm/snapshot request is served by the next frame, ~1 s later:
        // the photo shows the room as the request lands, watermark included.
        if FileManager.default.fileExists(atPath: snapshotRequestPath) {
            try? FileManager.default.removeItem(atPath: snapshotRequestPath)
            saveSnapshot(from: pixelBuffer)
        }

        if adaptor!.append(pixelBuffer, withPresentationTime: pts) {
            frameCount += 1
            segmentFrames += 1
            if frameCount % 60 == 0 {
                let elapsed = Double(frameCount) * captureInterval
                let mins = Int(elapsed) / 60
                let secs = Int(elapsed) % 60
                // Wall clock included: the frame-count elapsed drifts against
                // the wall (throttle overhead), and timelines get rebuilt
                // against timestamps, not counters.
                print("  \(frameCount) frames (\(mins)m \(secs)s elapsed, wall \(ts()))")
            }
            // Rotate on schedule: finalize this segment (moov written) and
            // let the next frame open a fresh file.
            if let segStart = segmentStartWall,
               Date().timeIntervalSince(segStart) >= rotationSeconds {
                print("[\(ts())] Rotating segment (>= \(Int(rotationSeconds))s).")
                rotateSegment()
            }
        } else {
            print("[\(ts())] Failed to append video frame \(frameCount)")
            var errText = "unknown"
            if let err = assetWriter?.error {
                print("Writer error: \(err)")
                errText = String(describing: err)
            }
            SessionJournal.log("writer_error", dayDir: journalDayDir,
                               fields: [("error", errText)], nums: [("frame", frameCount)])
        }
    }

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        // Snapshot writer state under the lock: rotateSegment()/stop() on
        // videoQueue may nil these refs (or mark inputs finished) while this
        // audioQueue callback is in flight. Appending to a finished input
        // merely returns false; the lock keeps the ref reads race-free.
        writerLock.lock()
        let active = writerStarted
        let input = audioWriterInput
        writerLock.unlock()
        guard active, let input, input.isReadyForMoreMediaData,
              input.append(sampleBuffer) else { return }
        // Don't spam — just silently skip failed audio appends
    }

    // MARK: - Timestamp watermark

    /// Burns the wall-clock capture time into the frame's pixels (top-right).
    /// Runs after the ready-check and before append, so dropped frames stay untouched.
    private func drawTimestamp(on pixelBuffer: CVPixelBuffer) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        // Text attributes depend on frame size — rebuild only when it changes
        if stampAttrsWidth != width {
            let fontSize = max(16.0, CGFloat(width) / 48.0)
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black
            shadow.shadowBlurRadius = max(2.0, fontSize / 12.0)
            stampAttrs = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium),
                .foregroundColor: NSColor.white,
                .shadow: shadow,
            ]
            stampAttrsWidth = width
        }
        guard let attrs = stampAttrs else { return }

        // Draw directly over the BGRA buffer: little-endian ARGB == BGRA bytes
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
              let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }

        let text = Self.stampFormatter.string(from: Date()) as NSString
        let size = text.size(withAttributes: attrs)
        let margin = max(12.0, CGFloat(width) / 48.0)

        // AppKit drawing is y-up like CGBitmapContext — no flip needed
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        text.draw(at: NSPoint(x: CGFloat(width) - size.width - margin,
                              y: CGFloat(height) - size.height - margin),
                  withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - Sleep/wake user support

/// "Cushion" for an accidental power-button press (or any explicit sleep)
/// after arming. Explicit sleep is a demand — macOS gives no veto, the
/// camera dies within seconds, and the process freezes within ~30 s. So the
/// support strategy is to tell the user at every moment they can be reached:
///   1. immediately (banner + sound during the grace window),
///   2. on wake (banner queues while locked, pops on unlock),
///   3. remotely (opt-in push to ntfy.sh-style endpoint),
/// plus a marker file that survives if the session never resumes in-process.
enum SleepSupport {
    private static let markerPath = NSHomeDirectory() + "/.securityrobot/interrupted_at"
    private static let pushURLPath = NSHomeDirectory() + "/.securityrobot/push_url"

    /// Optional remote-push endpoint (one URL line, e.g. an ntfy.sh topic).
    /// Absent file = push disabled.
    static let pushURL: String? = {
        guard let data = FileManager.default.contents(atPath: pushURLPath),
              let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return s
    }()

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }

    /// At arm time: a leftover marker means the previous session was cut
    /// short by sleep and never resumed in-process (Mac stayed asleep, or
    /// terminal was closed / machine rebooted before wake).
    static func reportStaleInterruption() {
        guard let data = FileManager.default.contents(atPath: markerPath),
              let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return }
        print("⚠️  Previous armed session was interrupted by system sleep at \(s) and never resumed — there is a coverage gap.")
        try? FileManager.default.removeItem(atPath: markerPath)
    }

    static func handleWillSleep() {
        let ts = stamp()
        print("\u{07}!!! SLEEP REQUESTED at \(ts) — recording pauses. The current segment is finalized by the stall watchdog ~10s after wake (footage since the last rotation is at risk only if the Mac is shut down or loses power while asleep). Recording resumes automatically on wake.")
        try? FileManager.default.createDirectory(
            atPath: (markerPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try? ts.write(toFile: markerPath, atomically: true, encoding: .utf8)

        // Best-effort and fast: the process freezes within ~30 s of this call.
        DispatchQueue.global().async {
            banner(message: "Recording paused by system sleep at \(ts). It resumes automatically on wake.", sound: true)
            push("⚠️ Security recording interrupted by system sleep at \(ts).")
        }
    }

    static func handleDidWake() {
        let ts = stamp()
        var paused = ""
        if let data = FileManager.default.contents(atPath: markerPath),
           let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let slept = DateFormatter("yyyy-MM-dd HH:mm:ss").date(from: s) {
            let mins = max(1, Int(Date().timeIntervalSince(slept) / 60))
            paused = mins >= 60 ? " (paused \(mins / 60) h \(mins % 60) min)" : " (paused \(mins) min)"
        }
        print("!!! WOKE at \(ts)\(paused) — camera starts delivering frames once the Mac is unlocked.")
        try? FileManager.default.removeItem(atPath: markerPath)

        DispatchQueue.global().async {
            banner(message: "Recording resumes\(paused). Camera starts once the Mac is unlocked.", sound: false)
            push("✅ Security recording resumed at \(ts)\(paused).")
        }
    }

    private static func banner(message: String, sound: Bool) {
        let soundPart = sound ? " sound name \"Sosumi\"" : ""
        runTool("/usr/bin/osascript", ["-e",
            "display notification \"\(message)\" with title \"Security Robot\"\(soundPart)"])
    }

    static func push(_ message: String) {
        guard let url = pushURL else { return }
        runTool("/usr/bin/curl", ["-s", "-m", "8", "-H", "Title: Security Robot", "-d", message, url])
    }

    private static func runTool(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try? p.run()
    }
}

extension DateFormatter {
    convenience init(_ format: String) {
        self.init()
        dateFormat = format
    }
}

// MARK: - Durable event journal

/// Append-only event journal next to the day's footage:
/// recordings/<day>/events.jsonl — one JSON object per line, fsynced on
/// write. Deliberately independent of stdout: stdout dies with the terminal
/// (SIGHUP/SIGPIPE) and with tee, which is exactly when the stop reason
/// matters most. The GUI app writes events.jsonl too — same file name, same
/// reader (session_player.py), one event format for both recorders.
enum SessionJournal {
    private static let isoFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZZZ"
        return f
    }()

    private static func esc(_ s: String) -> String {
        var out = ""
        for ch in s.unicodeScalars {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if ch.value < 0x20 { out += String(format: "\\u%04x", ch.value) }
                else { out.unicodeScalars.append(ch) }
            }
        }
        return out
    }

    /// Append one event. `fields` are string key/values (JSON-escaped),
    /// `nums` pass through unquoted. Opens/closes per call — events are rare
    /// (start / rotate / guard trips / stop), and closing after fsync makes
    /// every line crash-safe.
    static func log(_ event: String, dayDir: String,
                    fields: [(String, String)] = [],
                    nums: [(String, Int64)] = []) {
        guard !dayDir.isEmpty else { return }
        var parts = ["\"ts\":\"\(esc(isoFormatter.string(from: Date())))\"",
                     "\"event\":\"\(esc(event))\""]
        for (k, v) in fields { parts.append("\"\(esc(k))\":\"\(esc(v))\"") }
        for (k, v) in nums { parts.append("\"\(esc(k))\":\(v)") }
        let data = Data(("{" + parts.joined(separator: ",") + "}\n").utf8)
        let path = "\(dayDir)/events.jsonl"
        if let fh = FileHandle(forWritingAtPath: path) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
            fh.synchronizeFile()
        } else {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}

/// Build identity: run_timelapse.sh writes version.txt (git revision + build
/// time) next to the binary at every compile, so any recording can be traced
/// to the exact code that made it — read at runtime, kept out of the compile
/// so the single-file swiftc build (and the GUI app's build of this file)
/// stays untouched.
func buildVersion() -> String {
    let path = FileManager.default.currentDirectoryPath + "/version.txt"
    if let s = try? String(contentsOfFile: path, encoding: .utf8) {
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return "unknown (no version.txt)"
}
let PROCESS_START = Date()

// MARK: - Main

// Line-buffer stdout: when the launcher pipes output through `tee`, full
// buffering would hold sleep/wake markers in the pipe until the process
// exits — exactly when they are needed most.
setvbuf(stdout, nil, _IOLBF, 0)

SleepSupport.reportStaleInterruption()
print("Remote push: \(SleepSupport.pushURL != nil ? "enabled (~/.securityrobot/push_url)" : "disabled (create ~/.securityrobot/push_url with an ntfy.sh-style URL to enable)")")

// Options: --rotation SECONDS, --grace SECONDS (arming grace), and --help.
var rotationSeconds: TimeInterval = 3600
// Grace default comes from ~/.securityrobot/settings.json (grace_seconds —
// editable from the menu-bar's Arming grace submenu); the --grace flag
// overrides it for a single run. Absent file or key = 30 s.
var graceSeconds: TimeInterval = 30
if let settingsData = FileManager.default.contents(atPath: NSHomeDirectory() + "/.securityrobot/settings.json"),
   let obj = try? JSONSerialization.jsonObject(with: settingsData) as? [String: Any],
   let secs = (obj["grace_seconds"] as? NSNumber)?.doubleValue, secs >= 0 {
    graceSeconds = min(secs, 600)
}
var arguments = Array(CommandLine.arguments.dropFirst())
while let arg = arguments.first {
    arguments.removeFirst()
    if arg == "--rotation" {
        guard let value = arguments.first, let seconds = Double(value), seconds >= 60, seconds <= 86_400 else {
            print("Usage: timelapse [--rotation SECONDS]  (60–86400; default 3600 — one file per hour)")
            exit(1)
        }
        rotationSeconds = seconds
        arguments.removeFirst()
    } else if arg == "--grace" {
        guard let value = arguments.first, let seconds = Double(value), seconds >= 0, seconds <= 600 else {
            print("Usage: timelapse --grace SECONDS  (0–600; default 30 — arming grace before capture)")
            exit(1)
        }
        graceSeconds = seconds
        arguments.removeFirst()
    } else if arg == "--check-permissions" || arg == "--request-permissions" {
        // Handled after signal setup below (exits without starting capture).
    } else if arg == "--help" || arg == "-h" {
        print("Usage: timelapse [--rotation SECONDS] [--grace SECONDS]\n"
            + "  Records continuously (1 frame/s + audio) into recordings/<day>/, one MOV per rotation.\n"
            + "  --rotation SECONDS   segment length, 60–86400 (default 3600 — one file per hour)\n"
            + "  --grace SECONDS      arming grace before capture, 0–600 (default 30 — time to leave home)\n"
            + "  Ctrl+C exits gracefully; sleep and terminal close finalize the current file first.")
        exit(0)
    } else {
        print("Unknown option: \(arg) — try --help")
        exit(1)
    }
}
let recorder = TimeLapseRecorder(interval: 1.0, rotationSeconds: rotationSeconds, graceSeconds: graceSeconds)
print("Segment rotation: every \(Int(rotationSeconds / 60)) min (change with --rotation SECONDS).")
if graceSeconds > 0 {
    print("Arming grace: \(Int(graceSeconds)) s after launch before the camera starts (change with --grace SECONDS).")
}

// Notify the user around system sleep (accidental power button,  Sleep, lid close).
let wsCenter = NSWorkspace.shared.notificationCenter
wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
    SleepSupport.handleWillSleep()
}
wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
    SleepSupport.handleDidWake()
}

// Signal handlers: set the atomic flag and capture the sender — no complex
// work here (async-signal-safety). The actual shutdown, sender resolution,
// audit snapshot and journal write happen on the video queue in handleVideo().
// SA_SIGINFO gives us si_pid/si_uid: pid 0 = kernel/tty (terminal close),
// pid 1 = launchd (bootout/kickstart), anything else is the sending command —
// the difference between "disarmed" and "disarmed by whom" is exactly this.
// SIGHUP: closing the terminal window/tab (or its shell exiting) sends it to
// the whole process group — the default disposition kills the process
// instantly and the MOV is left unfinalized (no moov atom), so route it
// through the same graceful shutdown as Ctrl+C / SIGTERM.
// SIGPIPE: once the terminal is gone, stdout (the pipe to tee) is dead;
// ignoring it lets prints fail harmlessly instead of killing the process
// mid-finalize.
let stopSignalHandler: @convention(c) (Int32, UnsafeMutablePointer<siginfo_t>?, UnsafeMutableRawPointer?) -> Void = { sig, info, _ in
    OSAtomicIncrement32(&shouldStop)
    stopSignal = sig
    if let info = info {
        stopSenderPid = info.pointee.si_pid
        stopSenderUid = info.pointee.si_uid
    }
}
var stopSigact = sigaction()
stopSigact.__sigaction_u.__sa_sigaction = stopSignalHandler
stopSigact.sa_flags = SA_SIGINFO
sigaction(SIGINT, &stopSigact, nil)
sigaction(SIGTERM, &stopSigact, nil)
sigaction(SIGHUP, &stopSigact, nil)
signal(SIGPIPE, SIG_IGN)

if CommandLine.arguments.contains("--check-permissions") {
    let cam = AVCaptureDevice.authorizationStatus(for: .video)
    let mic = AVCaptureDevice.authorizationStatus(for: .audio)
    if cam == .authorized && mic == .authorized { exit(0) }
    if cam == .notDetermined || mic == .notDetermined { exit(2) }
    exit(1)
}

if CommandLine.arguments.contains("--request-permissions") {
    AVCaptureDevice.requestAccess(for: .video) { videoGranted in
        AVCaptureDevice.requestAccess(for: .audio) { audioGranted in
            exit((videoGranted && audioGranted) ? 0 : 1)
        }
    }
    dispatchMain()
}

AVCaptureDevice.requestAccess(for: .video) { videoGranted in
    guard videoGranted else {
        print("Camera access denied.")
        SessionJournal.log("start_failed", dayDir: TimeLapseRecorder.segmentDirectory(root: FileManager.default.currentDirectoryPath),
                           fields: [("why", "camera_denied"), ("version", buildVersion())])
        exit(1)
    }
    AVCaptureDevice.requestAccess(for: .audio) { audioGranted in
        guard audioGranted else { print("Mic access denied."); exit(1) }
        recorder.start()
    }
}

dispatchMain()
