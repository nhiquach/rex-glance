import CryptoKit
import Foundation

/// Computes second-pass delta diffs, SHA-256 artifact digests, and prior-round note anchor resolutions.
/// Phase 0 stub; Worker 1 implements the complete engine.
public enum DeltaDiffEngine {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    public static func diff(oldText: String, newText: String, contextLines: Int = 3) -> [DiffHunk] {
        []
    }

    public static func contentDigest(for text: String?) -> String? {
        text.map(sha256Hex)
    }

    public static func diffDigest(for hunks: [DiffHunk]) -> String? {
        guard !hunks.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(hunks) else { return nil }
        return sha256Hex(data)
    }

    public static func frameDigest(for pngData: Data?) -> String? {
        pngData.map(sha256Hex)
    }

    public static func resolvePriorNotes(
        _ notes: [SteeringNote],
        anchorLinesByNoteID: [UUID: [String]],
        currentLines: [String]
    ) -> [PriorNoteResolution] {
        []
    }
}
