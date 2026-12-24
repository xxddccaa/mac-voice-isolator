import AVFoundation
import Foundation
import VoiceIsolatorCore

@main
struct NoiseComparison {
    static let rate = Processor.rate

    static func appleEffect(_ samples: [Float]) throws -> [Float] {
        let description = AudioComponentDescription(componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_AUSoundIsolation, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        let effect = AVAudioUnitEffect(audioComponentDescription: description)
        let player = AVAudioPlayerNode()
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 2048)
        engine.attach(player)
        engine.attach(effect)
        engine.connect(player, to: effect, format: format)
        engine.connect(effect, to: engine.mainMixerNode, format: format)
        try engine.start()
        defer { engine.stop() }
        let parameters = effect.auAudioUnit.parameterTree
        precondition(parameters?.parameter(withAddress: 0)?.value == 100 && parameters?.parameter(withAddress: 1)?.value == 1)
        let delay = Int((effect.auAudioUnit.latency * Double(rate)).rounded())
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        input.frameLength = input.frameCapacity
        input.floatChannelData![0].update(from: samples, count: samples.count)
        player.scheduleBuffer(input)
        player.play()
        let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048)!
        var rendered: [Float] = []
        while rendered.count < samples.count + delay {
            let status = try engine.renderOffline(output.frameCapacity, to: output)
            guard status == .success, output.frameLength > 0 else { fatalError("AUSoundIsolation: \(status)") }
            rendered.append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
        }
        return Array(rendered[delay..<(delay + samples.count)])
    }

    static func extract(_ input: [Float], noise: NoiseStage?, voice: Processor.VoiceEngine) -> [Float] {
        noise?.reset()
        voice.reset()
        let noiseBlock = rate * 20 / 1000
        let voiceBlock: Int
        switch voice.source {
        case .extractor: voiceBlock = rate * Processor.minVoiceChunkMs / 1000
        case .microphone: voiceBlock = rate * Processor.minVerificationChunkMs / 1000
        }
        var denoised: [Float] = []
        for start in stride(from: 0, through: input.count - noiseBlock, by: noiseBlock) {
            let chunk = Array(input[start..<(start + noiseBlock)])
            denoised += (noise?.process(chunk) ?? chunk).map { min(1, max(-1, $0)) }
        }
        precondition(denoised.count > input.count - rate / 10)
        var output: [Float] = []
        for start in stride(from: 0, through: denoised.count - voiceBlock, by: voiceBlock) {
            let chunk = Array(denoised[start..<(start + voiceBlock)])
            output += voice.process(chunk)
        }
        precondition(output.count > (input.count - rate) / 3 && output.allSatisfy(\.isFinite))
        return output
    }

    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let work = URL(fileURLWithPath: CommandLine.arguments[2])
        let models = ModelFiles.at(directory: directory, profile: .lite)!
        let noise = NoiseStage(models: models)!
        func read(_ name: String) throws -> [Float] {
            let bytes = try Data(contentsOf: work.appendingPathComponent(name + ".f32"))
            return bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: work.path).sorted()
        for file in names where file.hasSuffix("-ref.f32") {
            let speaker = String(file.prefix(5))
            let sample = try read(speaker + "-ref")
            guard let voice = Processor.loadVoiceEngine(sample: sample, models: models),
                  let direct = Processor.loadVoiceEngine(sample: sample, models: models, mode: .verification) else {
                fatalError("Cannot enroll \(speaker)")
            }
            for test in names where test.hasPrefix(speaker + "-") && test.hasSuffix(".f32") && test != file {
                let name = String(test.dropLast(4))
                let raw = try read(name) + [Float](repeating: 0, count: rate * 2)
                let apple = try appleEffect(raw)
                for (label, signal, denoise, engine) in [("raw", raw, false, voice), ("au", apple, false, voice),
                                                          ("gt", raw, true, voice), ("au_gt", apple, true, voice),
                                                          ("verify", raw, false, direct), ("gt_verify", raw, true, direct)] {
                    guard let verifier = engine.verifier else { fatalError("Missing speaker verifier") }
                    let isolated = extract(signal, noise: denoise ? noise : nil, voice: engine)
                    for threshold: Float in [0.25, 0.35] {
                        var gate = VoiceGate()
                        let output = gate.process(isolated, threshold: threshold, evaluate: verifier.score)
                        var activity = VerifiedSpeech()
                        let triggered = activity.detected(output)
                        let url = work.appendingPathComponent("\(name)-\(label)-\(threshold).out")
                        try output.withUnsafeBytes { try Data($0).write(to: url) }
                        print("\(name),\(label),\(threshold),\(triggered ? 1 : 0)")
                    }
                }
            }
        }
    }
}
