import Foundation
import VoiceIsolatorCore

/// What the processing threads should do. Copied under a lock by each thread.
struct ProcessingOptions: Equatable {
    var enabled = true          // false = plain pass-through
    var removeNoise = true
    var extractVoice = false
    var chunkMs = 40
    var outputGainDB: Float = 0
    var verifySpeaker = false
    var verificationThreshold: Float = 0.35
    var verificationGateMode: VoiceGateMode = .smooth

    var voiceMode: VoiceMode { VoiceMode(extract: extractVoice, verify: verifySpeaker) }
}

/// Model files shipped inside the app bundle.
struct ModelFiles {
    let selection: ModelSelection
    let noise: URL
    let voxEnroll: URL
    let voxChunk: URL
    let speaker: URL

    static func inBundle(profile: ModelProfile = .standard) -> ModelFiles? {
        guard let base = Bundle.main.resourceURL?.appendingPathComponent("Models") else { return nil }
        return at(directory: base, profile: profile)
    }

    static func at(directory base: URL, profile: ModelProfile = .standard) -> ModelFiles? {
        let files: ModelFiles
        switch profile {
        case .standard:
            files = ModelFiles(selection: ModelSelection(profile),
                noise: base.appendingPathComponent("dpdfnet2_48khz_hr.onnx"),
                voxEnroll: base.appendingPathComponent("voxlock/enroll.onnx"),
                voxChunk: base.appendingPathComponent("voxlock/chunk_int8.onnx"),
                speaker: base.appendingPathComponent("speaker-campplus.onnx"))
        case .lite:
            let folder = base.appendingPathComponent("lite")
            files = ModelFiles(selection: ModelSelection(profile),
                noise: folder.appendingPathComponent("gtcrn_simple.onnx"),
                voxEnroll: folder.appendingPathComponent("enroll_fp16.onnx"),
                voxChunk: folder.appendingPathComponent("chunk_q8_mask.onnx"),
                speaker: folder.appendingPathComponent("campplus_zh_en_fp16.onnx"))
            guard files.hasSpeakerModel else { return nil }
        }
        guard [files.noise, files.voxEnroll, files.voxChunk].allSatisfy({
            FileManager.default.isReadableFile(atPath: $0.path)
        }) else { return nil }
        return files
    }

    static func select(_ selection: ModelSelection, standard: ModelFiles?, lite: ModelFiles?) -> ModelFiles? {
        func files(_ profile: ModelProfile) -> ModelFiles? { profile == .lite ? lite : standard }
        guard let noise = files(selection.noise), let voice = files(selection.extraction),
              let verification = files(selection.verification) else { return nil }
        return ModelFiles(selection: selection, noise: noise.noise, voxEnroll: voice.voxEnroll,
                          voxChunk: voice.voxChunk, speaker: verification.speaker)
    }

    var hasSpeakerModel: Bool { FileManager.default.isReadableFile(atPath: speaker.path) }
}
