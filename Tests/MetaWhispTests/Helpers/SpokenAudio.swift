import Foundation

/// Recordings for tests that need speech, or the lack of it, to be real: the
/// speech detector judges sound, so a constant signal is no stand-in for a voice.
enum SpokenAudio {
    /// "When can you send the proposal?" — 1.3 s, spoken by the machine.
    static let question = sentence("question")
    /// "The weather was nice this weekend." — spoken by the machine.
    static let statement = sentence("statement")

    /// A spoken fixture from `Fixtures/LiveHints`: 16-bit mono WAV at 16 kHz.
    static func sentence(_ fixture: String) -> [Float] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Helpers
            .deletingLastPathComponent()   // MetaWhispTests
            .appendingPathComponent("Fixtures/LiveHints/\(fixture).wav")
        guard let data = try? Data(contentsOf: url) else {
            fatalError("the spoken fixture \(fixture).wav cannot be read")
        }
        var offset = 12
        while offset + 8 <= data.count {
            let identifier = String(data: data.subdata(in: offset ..< offset + 4), encoding: .ascii) ?? ""
            let size = Int(data.subdata(in: offset + 4 ..< offset + 8).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            if identifier == "data" {
                let end = min(offset + 8 + size, data.count)
                return stride(from: offset + 8, to: end - 1, by: 2).map { index in
                    let raw = Int16(littleEndian: data.subdata(in: index ..< index + 2)
                        .withUnsafeBytes { $0.loadUnaligned(as: Int16.self) })
                    return Float(raw) / 32_768
                }
            }
            offset += 8 + size + (size % 2)
        }
        fatalError("the spoken fixture \(fixture).wav holds no audio")
    }

    /// Room noise at the level of a quiet built-in microphone (RMS about 0.001,
    /// above the "too quiet" floor), the same every run.
    static func roomNoise(_ seconds: Double) -> [Float] {
        var state: UInt32 = 12_345
        return (0 ..< Int(seconds * 16_000)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state >> 8) / Float(1 << 24) - 0.5) * 0.004
        }
    }
}
