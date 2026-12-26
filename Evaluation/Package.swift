// swift-tools-version: 6.2
import PackageDescription

// Compares local models on a Mac. Neither app target depends on this package, so
// a candidate can be downloaded and tried here without anything shipping.
let package = Package(
    name: "CheerioEvaluation",
    platforms: [.macOS("27.0")],
    dependencies: [
        .package(path: "../CheerioKit"),
        // Same exact pin and trait as CheerioKit. Change both together.
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            exact: "0.18.4",
            traits: ["Diarizer"]
        ),
    ],
    targets: [
        .target(name: "EvaluationCore"),
        .executableTarget(
            name: "cheerio-eval",
            dependencies: [
                "EvaluationCore",
                .product(name: "CheerioKit", package: "CheerioKit"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .testTarget(name: "EvaluationCoreTests", dependencies: ["EvaluationCore"]),
    ]
)
