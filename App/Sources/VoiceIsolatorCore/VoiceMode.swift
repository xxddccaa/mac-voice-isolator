import Foundation

public enum VoiceMode: String, CaseIterable {
    case noise, isolation, verification, verified

    public init(extract: Bool, verify: Bool) {
        switch (extract, verify) {
        case (false, false): self = .noise
        case (true, false): self = .isolation
        case (false, true): self = .verification
        case (true, true): self = .verified
        }
    }

    public init(defaults: UserDefaults) {
        let legacyNoiseOnly = defaults.object(forKey: "onlyMyVoice") as? Bool == false
        self = defaults.string(forKey: "voiceMode").flatMap(Self.init(rawValue:)) ?? (legacyNoiseOnly ? .noise : .verified)
    }

    public var extracts: Bool { self == .isolation || self == .verified }
    public var verifies: Bool { self == .verification || self == .verified }
    public var needsSample: Bool { self != .noise }
}

public enum ModelProfile: String, CaseIterable {
    case standard, lite
}

public struct ModelSelection: Hashable {
    public var noise: ModelProfile
    public var extraction: ModelProfile
    public var verification: ModelProfile

    public var uniform: ModelProfile? { noise == extraction && extraction == verification ? noise : nil }

    public init(_ profile: ModelProfile) {
        noise = profile
        extraction = profile
        verification = profile
    }

    public init(defaults: UserDefaults, liteAvailable: Bool) {
        let previous = defaults.string(forKey: "modelProfile").flatMap(ModelProfile.init(rawValue:)) ?? .standard
        self.init(liteAvailable ? previous : .standard)
        guard liteAvailable, let saved = defaults.dictionary(forKey: "stageModels") as? [String: String],
              let noise = saved["noise"].flatMap(ModelProfile.init(rawValue:)),
              let extraction = saved["extraction"].flatMap(ModelProfile.init(rawValue:)),
              let verification = saved["verification"].flatMap(ModelProfile.init(rawValue:)) else { return }
        self.noise = noise
        self.extraction = extraction
        self.verification = verification
    }

    public func save(to defaults: UserDefaults) {
        if let uniform {
            defaults.set(uniform.rawValue, forKey: "modelProfile")
            defaults.removeObject(forKey: "stageModels")
        } else {
            defaults.set(["noise": noise.rawValue, "extraction": extraction.rawValue,
                          "verification": verification.rawValue], forKey: "stageModels")
        }
    }
}
