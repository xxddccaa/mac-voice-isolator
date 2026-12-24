import Foundation

/// The enrolled voice, kept locally as raw 48 kHz float samples with private
/// file permissions (`0700` directory, `0600` file).
public enum VoiceSampleStore {
    public static let minimumSamples = 48000 * 3

    public static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceIsolator", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("voice-sample-48k.f32")
    }

    public static func load(from fileURL: URL = url) -> [Float]? {
        guard let data = try? Data(contentsOf: fileURL),
              data.count % MemoryLayout<Float>.size == 0 else { return nil }
        let count = data.count / MemoryLayout<Float>.size
        guard count >= minimumSamples else { return nil }
        var samples = [Float](repeating: 0, count: count)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return samples
    }

    public static func save(_ samples: [Float], to fileURL: URL = url) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    public static func delete(at fileURL: URL = url) throws {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}
