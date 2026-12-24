import Foundation
import VoiceIsolatorCore

/// Loaded VoxLock engines, shared by every `Processor` (there is a new one for
/// each call). Loading takes seconds and competes with the live audio, so it
/// happens once per voice sample, in-flight loads for the same sample are
/// shared, and the app preloads at launch so calls start in voice mode.
/// Keeps only the newest sample's engine. An engine is used by one voice
/// thread at a time: a Processor's threads have stopped before the next starts.
final class VoiceEngineCache {
    static let shared = VoiceEngineCache()

    struct Key: Hashable {
        let sampleHash: Int
        let selection: ModelSelection
        var mode: VoiceMode
    }

    private let lock = NSLock()
    private var current: (key: Key, engine: Processor.VoiceEngine)?
    private var waiting: [Key: [(Processor.VoiceEngine?) -> Void]] = [:]
    /// The sample asked for last: only its engine may be cached, so an older
    /// load finishing late can't replace it, and a deleted one is never kept.
    private var newestKey: Key?

    static func key(for sample: [Float], selection: ModelSelection = ModelSelection(.standard),
                    mode: VoiceMode = .verified) -> Key {
        Key(sampleHash: AudioDSP.sampleHash(sample), selection: selection, mode: mode)
    }

    func cached(key: Key) -> Processor.VoiceEngine? {
        lock.lock()
        defer { lock.unlock() }
        return current?.key == key ? current?.engine : nil
    }

    /// Calls `completion` (on a background queue) with the engine for `key`,
    /// loading it unless it is cached or already loading. Nil if it failed.
    func load(key: Key, sample: [Float], models: ModelFiles?,
              completion: @escaping (Processor.VoiceEngine?) -> Void) {
        lock.lock()
        newestKey = key
        if let current, current.key == key {
            let engine = current.engine
            lock.unlock()
            DispatchQueue.global(qos: .userInteractive).async { completion(engine) }
            return
        }
        if waiting[key] != nil {
            waiting[key]?.append(completion)
            lock.unlock()
            return
        }
        waiting[key] = [completion]
        lock.unlock()

        DispatchQueue.global(qos: .userInteractive).async { [self] in
            let engine = Processor.loadVoiceEngine(sample: sample, models: models, mode: key.mode)
            lock.lock()
            if let engine, key == newestKey { current = (key, engine) }
            let callbacks = waiting.removeValue(forKey: key) ?? []
            lock.unlock()
            callbacks.forEach { $0(engine) }
        }
    }

    /// Drops the cached engine (the voice sample was deleted) and keeps any
    /// load still running from caching its result.
    func clear() {
        lock.lock()
        current = nil
        newestKey = nil
        lock.unlock()
    }

    /// Starts loading so the next call can begin in voice mode.
    func preload(sample: [Float], models: ModelFiles?, mode: VoiceMode = .verified) {
        let key = Self.key(for: sample, selection: models?.selection ?? ModelSelection(.standard), mode: mode)
        load(key: key, sample: sample, models: models) { _ in }
    }
}
