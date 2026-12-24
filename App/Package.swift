// swift-tools-version:5.9
import PackageDescription

// Static sherpa-onnx + onnxruntime libraries (arm64), downloaded by
// scripts/fetch-deps.sh into App/Vendor/sherpa-onnx/lib.
let sherpaLibDir = Context.packageDirectory + "/Vendor/sherpa-onnx/lib"
let sherpaLibs = [
    "sherpa-onnx-c-api",
    "sherpa-onnx-core",
    "sherpa-onnx-fst",
    "sherpa-onnx-fstfar",
    "sherpa-onnx-kaldifst-core",
    "kaldi-decoder-core",
    "kaldi-hmm-gmm-core",
    "kaldi-native-fbank-core",
    "kaldi-native-io-core",
    "kissfft-float",
    "ssentencepiece_core",
    "utf8proc",
    "onnxruntime",
]

let package = Package(
    name: "VoiceIsolator",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "CAudioIO", path: "Sources/CAudioIO"),
        .target(name: "CSherpaOnnx", path: "Sources/CSherpaOnnx"),
        .target(
            name: "VoiceIsolatorCore",
            path: "Sources/VoiceIsolatorCore",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("AVFoundation"),
            ]
        ),
        .executableTarget(
            name: "VoiceIsolator",
            dependencies: ["VoiceIsolatorCore", "CAudioIO", "CSherpaOnnx"],
            path: "Sources/VoiceIsolator",
            linkerSettings: [
                .unsafeFlags(["-L", sherpaLibDir] + sherpaLibs.map { "-l" + $0 }),
                .linkedLibrary("c++"),
                .linkedFramework("Foundation"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        // Fast pure-Swift unit tests (no sherpa-onnx or model files required):
        //   cd App && swift test --filter VoiceIsolatorCoreTests
        .testTarget(
            name: "VoiceIsolatorCoreTests",
            dependencies: ["VoiceIsolatorCore"],
            path: "Tests/VoiceIsolatorCoreTests"
        ),
        // Real-time tests of the processing chain. Need the models from
        // scripts/fetch-deps.sh and take about a minute: cd App && swift test
        .testTarget(
            name: "VoiceIsolatorTests",
            dependencies: ["VoiceIsolator", "VoiceIsolatorCore", "CAudioIO"],
            path: "Tests/VoiceIsolatorTests"
        ),
    ]
)
