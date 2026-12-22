import Foundation

@main
struct VoiceModeTest {
    static func main() {
        let suite = "voice-mode-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(VoiceMode(defaults: defaults) == .verified)
        defaults.set(false, forKey: "onlyMyVoice")
        precondition(VoiceMode(defaults: defaults) == .noise)
        var combinations = Set<VoiceMode>()
        for extract in [true, false] {
            for verify in [true, false] {
                let mode = VoiceMode(extract: extract, verify: verify)
                combinations.insert(mode)
                precondition(mode.extracts == extract && mode.verifies == verify)
                precondition(mode.needsSample == (extract || verify))
                defaults.set(mode.rawValue, forKey: "voiceMode")
                precondition(VoiceMode(defaults: defaults) == mode)
            }
        }
        precondition(combinations.count == 4)
        precondition(VoiceMode(extract: false, verify: true) == .verification)
        precondition(VoiceMode(extract: true, verify: true).rawValue == "verified")
        precondition(VoiceMode(extract: true, verify: false).rawValue == "isolation")
        precondition(VoiceMode(extract: false, verify: false).rawValue == "noise")
        defaults.set("lite", forKey: "modelProfile")
        precondition(ModelSelection(defaults: defaults, liteAvailable: true).uniform == .lite)
        var recipes = Set<ModelSelection>()
        for noise in ModelProfile.allCases {
            for extraction in ModelProfile.allCases {
                for verification in ModelProfile.allCases {
                    var selection = ModelSelection(noise)
                    selection.extraction = extraction
                    selection.verification = verification
                    selection.save(to: defaults)
                    recipes.insert(selection)
                    precondition(ModelSelection(defaults: defaults, liteAvailable: true) == selection)
                    precondition(ModelSelection(defaults: defaults, liteAvailable: false).uniform == .standard)
                    precondition((selection.uniform != nil) == (noise == extraction && extraction == verification))
                }
            }
        }
        precondition(recipes.count == 8)
        print("Voice chain: four independent combinations and saved modes passed")
    }
}
