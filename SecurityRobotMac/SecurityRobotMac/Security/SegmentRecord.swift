import Foundation

/// Signed sidecar describing one finished segment: digest + timing metadata.
/// Written as `<segment>.sig.json` next to the .mov so each file is
/// individually verifiable, independent of the session manifest.
struct SegmentRecord: Codable, Equatable {
    let file: String
    let sha256: String
    let bytes: Int64
    let startWallClock: Date
    let endWallClock: Date
    let ptsStart: Double
    let ptsEnd: Double
    let frames: Int
    /// Capture fps the segment was written at (from the pipeline's active
    /// throttle). Optional so sidecars signed before this field existed
    /// still decode — and canonical re-encoding omits the key, so their
    /// signatures verify unchanged. The timeline uses it to detect frames
    /// lost to stalls *inside* a segment (no rotation happened, so no
    /// inter-segment gap fires).
    let fps: Double?
    let keyFingerprint: String
    let algorithm: String
}

struct SegmentSidecar: Codable {
    let record: SegmentRecord
    /// Base64 signature over the canonical JSON bytes of `record`.
    let signature: String
    /// Export text of the signer's public key — makes each sidecar
    /// self-contained (verifiable on another machine with the exported key).
    let publicKey: String
}

// MARK: Canonical encoding

extension SegmentRecord {
    /// Canonical JSON: sorted keys, no whitespace, dates as unix seconds.
    /// The signature is made over exactly these bytes, and the verifier
    /// re-encodes the decoded record the same way before checking it.
    func canonicalData() throws -> Data {
        try Self.canonicalEncoder.encode(self)
    }

    static let canonicalEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static let fileEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    static let fileDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    static func decodeSidecar(from data: Data) -> SegmentSidecar? {
        try? fileDecoder.decode(SegmentSidecar.self, from: data)
    }

    static func loadSidecar(for segment: URL) -> SegmentSidecar? {
        let sidecarURL = segment.deletingPathExtension().appendingPathExtension("mov.sig.json")
        guard let data = try? Data(contentsOf: sidecarURL) else { return nil }
        return decodeSidecar(from: data)
    }
}
