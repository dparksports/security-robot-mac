import AVFoundation
import CryptoKit
import Foundation
import os

/// Hashing + per-segment sidecar signing shared by the capture pipeline
/// (writing) and the verifier (reading).
enum IntegrityService {
    /// Streaming SHA-256 of a file, hex-encoded. Returns nil on read failure.
    static func hashFile(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            } catch {
                Logger.integrity.error("Hash read failed on \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return nil
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return IntegrityKey.hex(hasher.finalize())
    }

    /// Builds the SegmentRecord for a finished segment, signs it, writes the
    /// `.mov.sig.json` sidecar, and appends the manifest line. Returns the
    /// record on success. Call from the integrity queue.
    @discardableResult
    static func signSegment(at url: URL,
                            frames: Int,
                            startWallClock: Date,
                            endWallClock: Date,
                            firstPTS: CMTime,
                            lastPTS: CMTime,
                            captureFPS: Double? = nil,
                            key: IntegrityKey = .shared,
                            manifest: ManifestWriter?) -> SegmentRecord? {
        guard let sha256 = hashFile(at: url),
              let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path))?[
                  .size] as? Int64 else {
            Logger.integrity.error("Cannot hash segment \(url.lastPathComponent, privacy: .public) — skipping sidecar")
            return nil
        }

        let record = SegmentRecord(
            file: url.lastPathComponent,
            sha256: sha256,
            bytes: bytes,
            startWallClock: startWallClock,
            endWallClock: endWallClock,
            ptsStart: firstPTS.isValid ? CMTimeGetSeconds(firstPTS) : 0,
            ptsEnd: lastPTS.isValid ? CMTimeGetSeconds(lastPTS) : 0,
            frames: frames,
            fps: captureFPS,
            keyFingerprint: key.publicKeyFingerprint,
            algorithm: key.algorithmName
        )

        guard let canonical = try? record.canonicalData(),
              let signature = try? key.sign(canonical) else {
            Logger.integrity.fault("Segment signing failed for \(url.lastPathComponent, privacy: .public)")
            return nil
        }

        let sidecar = SegmentSidecar(
            record: record,
            signature: signature.base64EncodedString(),
            publicKey: key.publicKeyExportText
        )
        guard let data = try? SegmentRecord.fileEncoder.encode(sidecar) else { return nil }
        let sidecarURL = url.deletingPathExtension().appendingPathExtension("mov.sig.json")
        do {
            try data.write(to: sidecarURL, options: .atomic)
        } catch {
            Logger.integrity.error("Sidecar write failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        manifest?.appendSegment(record)
        Logger.integrity.info("Segment signed: \(url.lastPathComponent, privacy: .public) (\(record.frames) frames)")
        return record
    }
}
