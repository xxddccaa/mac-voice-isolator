import AudioToolbox
import CAudioIO
import CoreAudio
import Foundation
import VoiceIsolatorCore

enum PipelineError: LocalizedError {
    case audioUnit(String, OSStatus)
    case noVirtualMic
    case noMicrophone

    var errorDescription: String? {
        switch self {
        case let .audioUnit(step, status): return "音频设备操作失败（\(step)，错误码 \(status)）。"
        case .noVirtualMic: return "未安装虚拟麦克风驱动。"
        case .noMicrophone: return "未找到可用麦克风。"
        }
    }
}

/// Owns the two AUHAL units (real mic in, virtual mic out) and the processor
/// thread that connects them.
final class AudioPipeline {
    private let io: UnsafeMutablePointer<vi_io>
    private var inputUnit: AudioUnit?
    private var outputUnit: AudioUnit?
    private var deferredOutput = false
    private var outputStarted = false
    private var previewBuffer = [Float](repeating: 0, count: 16384)
    private(set) var processor: Processor?
    private(set) var inputDevice: AudioDevice?

    init() {
        io = vi_io_create(65536, 262144, 8192)!
    }

    deinit {
        stop()
        vi_io_destroy(io)
    }

    var isRunning: Bool { processor != nil }

    func start(input: AudioDevice, output: AudioDevice, models: ModelFiles?,
               options: () -> ProcessingOptions, voiceSample: [Float]?, localOnly: Bool = false,
               handsFree: Bool = false) throws {
        stop()
        vi_io_reset(io)
        deferredOutput = handsFree

        do {
            let inRate = try makeInputUnit(device: input.id)
            try check(AudioOutputUnitStart(inputUnit!), "启动麦克风")
            if !localOnly { try makeOutputUnit(device: output.id) }

            let processor = Processor(io: io, inputRate: inRate, models: models, handsFree: handsFree)
            processor.update(options: options())
            processor.update(voiceSample: voiceSample)
            processor.start()
            self.processor = processor
            inputDevice = input

            if !localOnly && !handsFree { try startOutput() }
        } catch {
            stop()
            throw error
        }
    }

    func keepPreRoll() {
        guard deferredOutput, !outputStarted else { return }
        let available = vi_ring_available(io.pointee.out_ring)
        let keep = Processor.rate * 240 / 1000
        if available > keep { _ = vi_ring_discard(io.pointee.out_ring, available - keep) }
    }

    func startOutput() throws {
        guard let outputUnit else { throw PipelineError.noVirtualMic }
        guard !outputStarted else { return }
        try check(AudioOutputUnitStart(outputUnit), "启动虚拟麦克风")
        outputStarted = true
    }

    func closeDictationOutput() throws {
        guard deferredOutput, let outputUnit else { return }
        if outputStarted {
            try check(AudioOutputUnitStop(outputUnit), "停止虚拟麦克风")
            outputStarted = false
        }
        vi_io_reset_output(io)
    }

    func stop() {
        if let u = inputUnit {
            AudioOutputUnitStop(u)
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
        }
        if let u = outputUnit {
            AudioOutputUnitStop(u)
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
        }
        inputUnit = nil
        outputUnit = nil
        deferredOutput = false
        outputStarted = false
        io.pointee.input_unit = nil
        processor?.stop()
        processor = nil
        inputDevice = nil
    }

    func takeLevels() -> (input: Float, output: Float) {
        let input = vi_io_take_input_peak(io)
        if outputUnit == nil, isRunning {
            let count = previewBuffer.withUnsafeMutableBufferPointer { buffer in
                vi_ring_read(io.pointee.out_ring, buffer.baseAddress, buffer.count)
            }
            let peak = previewBuffer.prefix(count).reduce(Float.zero) { max($0, abs($1)) }
            return (input, peak)
        }
        return (input, vi_io_take_output_peak(io))
    }

    var underruns: UInt32 { vi_io_get_counters(io).underruns }

    /// Glitch counters for diagnostics: (underruns, input overflows, output
    /// discards, mic frames received at the device rate).
    var counters: (underruns: UInt32, overflows: UInt32, discards: UInt32, inputFrames: UInt64) {
        let c = vi_io_get_counters(io)
        return (c.underruns, c.overflows, c.discards, c.input_frames)
    }

    // MARK: - AUHAL setup

    private func newHALUnit() throws -> AudioUnit {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw PipelineError.audioUnit("查找音频组件", -1)
        }
        var unit: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &unit), "创建音频单元")
        return unit!
    }

    /// Returns the mic's sample rate.
    private func makeInputUnit(device: AudioDeviceID) throws -> Double {
        let unit = try newHALUnit()
        inputUnit = unit

        var enable: UInt32 = 1
        var disable: UInt32 = 0
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                       &enable, UInt32(MemoryLayout<UInt32>.size)), "启用麦克风输入")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                       &disable, UInt32(MemoryLayout<UInt32>.size)), "关闭麦克风输出")

        var dev = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "选择麦克风")

        // The HAL unit does not resample on the input side, so ask for the
        // device's own rate and convert later.
        var hw = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
                                       &hw, &size), "读取麦克风格式")
        let rate = hw.mSampleRate > 0 ? hw.mSampleRate : 48000

        var fmt = monoFloat(rate: rate, channels: 1)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                       &fmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                  "设置麦克风格式")

        var maxFrames: UInt32 = 8192
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                             &maxFrames, UInt32(MemoryLayout<UInt32>.size))

        try check(vi_attach_input(io, unit), "绑定麦克风回调")
        try check(AudioUnitInitialize(unit), "初始化麦克风")
        return rate
    }

    private func makeOutputUnit(device: AudioDeviceID) throws {
        let unit = try newHALUnit()
        outputUnit = unit

        var dev = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "选择虚拟麦克风")

        var fmt = monoFloat(rate: Double(Processor.rate), channels: 2)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                       &fmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                  "设置虚拟麦克风格式")

        try check(vi_attach_output(io, unit), "绑定虚拟麦克风回调")
        try check(AudioUnitInitialize(unit), "初始化虚拟麦克风")
    }

    /// Non-interleaved 32-bit float.
    private func monoFloat(rate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0)
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        if status != noErr {
            throw PipelineError.audioUnit(step, status)
        }
    }
}
