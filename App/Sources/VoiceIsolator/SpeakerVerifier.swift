import CSherpaOnnx
import Foundation

final class SpeakerVerifier {
    private let extractor: OpaquePointer
    private let reference: [Float]

    init?(model: URL, sample: [Float]) {
        guard FileManager.default.isReadableFile(atPath: model.path),
              sample.count >= 3 * Processor.rate else { return nil }
        let handle = model.path.withCString { path in
            "cpu".withCString { provider in
                var config = SherpaOnnxSpeakerEmbeddingExtractorConfig()
                config.model = path
                config.provider = provider
                config.num_threads = 1
                return SherpaOnnxCreateSpeakerEmbeddingExtractor(&config)
            }
        }
        guard let handle else { return nil }
        guard let vector = Self.embedding(sample, rate: Processor.rate, extractor: handle) else {
            SherpaOnnxDestroySpeakerEmbeddingExtractor(handle)
            return nil
        }
        extractor = handle
        reference = vector
    }

    deinit { SherpaOnnxDestroySpeakerEmbeddingExtractor(extractor) }

    func score(_ samples: [Float]) -> Float? {
        guard let vector = Self.embedding(samples, rate: 16000, extractor: extractor) else { return nil }
        return Self.similarity(reference, vector)
    }

    func consistentEnrollment(_ samples: [Float]) -> Bool {
        let length = samples.count / 3
        guard length >= Processor.rate else { return false }
        var voices: [[Float]] = []
        for index in 0..<3 {
            let segment = Array(samples[(index * length)..<((index + 1) * length)])
            guard let vector = Self.embedding(segment, rate: Processor.rate, extractor: extractor),
                  voices.allSatisfy({ Self.similarity($0, vector) >= 0.28 }) else { return false }
            voices.append(vector)
        }
        return true
    }

    private static func similarity(_ first: [Float], _ second: [Float]) -> Float {
        zip(first, second).reduce(0) { $0 + $1.0 * $1.1 }
    }

    private static func embedding(_ samples: [Float], rate: Int, extractor: OpaquePointer) -> [Float]? {
        let energy = samples.reduce(Float.zero) { $0 + $1 * $1 }
        guard samples.count >= rate / 2, energy.isFinite, energy > Float(samples.count) * 0.000004,
              let stream = SherpaOnnxSpeakerEmbeddingExtractorCreateStream(extractor) else { return nil }
        defer { SherpaOnnxDestroyOnlineStream(stream) }
        samples.withUnsafeBufferPointer { buffer in
            SherpaOnnxOnlineStreamAcceptWaveform(stream, Int32(rate), buffer.baseAddress, Int32(buffer.count))
        }
        SherpaOnnxOnlineStreamInputFinished(stream)
        guard SherpaOnnxSpeakerEmbeddingExtractorIsReady(extractor, stream) != 0,
              let result = SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(extractor, stream) else { return nil }
        defer { SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(result) }
        let dimension = Int(SherpaOnnxSpeakerEmbeddingExtractorDim(extractor))
        guard dimension > 0 else { return nil }
        let vector = UnsafeBufferPointer(start: result, count: dimension)
        let magnitude = sqrt(vector.reduce(Float.zero) { $0 + $1 * $1 })
        guard magnitude.isFinite, magnitude > 0 else { return nil }
        return vector.map { $0 / magnitude }
    }
}
