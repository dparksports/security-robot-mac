import CoreVideo
import Foundation
import os
import UserNotifications

/// Infrared night capture helpers: driveway/yard monitoring after dark with
/// an external 850 nm IR illuminator aimed at the scene. The Mac camera's
/// fixed filter passes 850 nm dimly and blocks the covert 940 nm band almost
/// entirely, and the raw IR frame lands near black on screen. macOS also has
/// no custom-exposure API (`setExposureModeCustom` and the format
/// duration/ISO bounds are iOS-only), so the compensation is software-side:
/// the pipeline freezes white balance (AWB hunts on IR's false colors),
/// measures the raw frame's luminance, and tonemaps with adaptive digital
/// gain + a gamma lift. This file carries that tonemap, the luminance
/// sampler, the grading function that turns a reading into user guidance
/// (the "night check"), and the "enabled" notification so the user always
/// knows IR recording is on.

/// In-place tonemap for night frames: collapse the IR image's false colors
/// to luma, apply the adaptive digital gain, then lift into a visible
/// grayscale. Call on the video queue only (base-address locking is not
/// reentrant).
enum IRTonemap {
    /// Shadow lift for the near-black raw IR frame. γ 0.5 maps mid-gray to
    /// ~75% without clipping highlights.
    static let gamma: Double = 0.5

    private static let gammaLUT: [UInt8] = {
        (0...255).map { UInt8((255.0 * pow(Double($0) / 255.0, gamma)).rounded()) }
    }()

    /// `gain` is the pipeline's adaptive exposure compensation (see
    /// `CapturePipeline.updateNightGainIfNeeded`) — applied linearly before
    /// the gamma lift, saturating at white. Detection ran on the raw frame
    /// before this call, so trigger math is unaffected; everything
    /// downstream — event thumbnails, alarm/push photos, the encoder — sees
    /// the visible version. Same luma weights as MotionDetector's grid so
    /// the two agree about "what the sensor saw".
    static func apply(to pixelBuffer: CVPixelBuffer, gain: Float = 1) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        for row in 0..<height {
            let pixels = base.advanced(by: row * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for col in 0..<width {
                let offset = col * 4 // BGRA: B, G, R, A
                let luma = (29 * Int(pixels[offset]) + 150 * Int(pixels[offset + 1])
                            + 77 * Int(pixels[offset + 2])) >> 8
                let gray = gammaLUT[min(255, Int(Float(luma) * gain))]
                pixels[offset] = gray
                pixels[offset + 1] = gray
                pixels[offset + 2] = gray
            }
        }
    }

    /// Raw-frame luminance stats for the night AE loop and the night check —
    /// sampled BEFORE the tonemap, because exposure decisions judge the
    /// sensor signal, not the display-lifted version.
    struct Stats {
        var meanLuma: Double          // 0...255 raw luma
        var saturatedFraction: Double // samples at or near white
    }

    static func sampleStats(of pixelBuffer: CVPixelBuffer) -> Stats {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return Stats(meanLuma: 0, saturatedFraction: 0)
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, width / 64)
        let stepY = max(1, height / 36)

        var total = 0
        var saturated = 0
        var count = 0
        var row = 0
        while row < height {
            var col = 0
            while col < width {
                let offset = row * bytesPerRow + col * 4 // BGRA: B, G, R, A
                let luma = (29 * Int(pixels[offset]) + 150 * Int(pixels[offset + 1])
                            + 77 * Int(pixels[offset + 2])) >> 8
                total += luma
                if luma >= 250 { saturated += 1 }
                count += 1
                col += stepX
            }
            row += stepY
        }
        guard count > 0 else { return Stats(meanLuma: 0, saturatedFraction: 0) }
        return Stats(meanLuma: Double(total) / Double(count),
                     saturatedFraction: Double(saturated) / Double(count))
    }
}

/// The night check: grades a raw luminance reading into the guidance shown
/// on the Status tab while armed. Users can't see infrared themselves, so
/// this is how they verify the illuminator — wavelength, power, aim — from
/// the app instead of a guess and a second trip outside.
struct IRNightCheck: Equatable {
    enum Verdict: Equatable {
        case ok, dim, tooDark, blownOut
    }

    let verdict: Verdict
    let meanLuma: Double
    let saturatedFraction: Double

    var isHealthy: Bool { verdict == .ok }

    var message: String {
        switch verdict {
        case .ok:
            return "Night scene reads well — detection and recordings have usable brightness."
        case .dim:
            return "Scene is dim but workable — more IR power (or a closer/wider illuminator) will sharpen detections."
        case .tooDark:
            return "Almost no infrared reaching the sensor — check the illuminator is 850 nm (940 nm is mostly blocked), powered, and aimed at the scene."
        case .blownOut:
            return "Parts of the scene are blown out — move the illuminator farther off the camera axis or add a diffuser."
        }
    }

    static func grade(meanLuma: Double, saturatedFraction: Double) -> IRNightCheck {
        let verdict: Verdict
        if saturatedFraction > 0.05 {
            verdict = .blownOut
        } else if meanLuma < 10 {
            verdict = .tooDark
        } else if meanLuma < 45 {
            verdict = .dim
        } else {
            verdict = .ok
        }
        return IRNightCheck(verdict: verdict, meanLuma: meanLuma,
                            saturatedFraction: saturatedFraction)
    }
}

/// Posted when an armed session starts with night capture on, so the user
/// is always told infrared recording turned on (and that grayscale clips
/// and photos are expected, not a fault). Fixed identifier so consecutive
/// armings replace the banner instead of stacking.
enum IRNightNotifier {
    static func notifyEnabled() {
        let content = UNMutableNotificationContent()
        content.title = "Infrared night capture enabled"
        content.body = "This armed session records brightened grayscale via your IR illuminator. Detection photos and pushes are grayscale too — that's expected."
        let request = UNNotificationRequest(identifier: "securityrobotmac.ir-night-enabled",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Logger.app.error("IR night notification failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
