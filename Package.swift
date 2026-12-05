// swift-tools-version: 6.4
import PackageDescription

let strictSwiftSettings: [SwiftSetting] = [
    .treatAllWarnings(as: .error),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .strictMemorySafety(),
]

let package = Package(
    name: "fcheck",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "FCheckCore", targets: ["FCheckCore"]),
        .executable(name: "fcheck", targets: ["fcheck"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "604.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/g-cqd/Aemi.git", revision: "6fedd6afa051a1f3fc4d0f1a5ec95e7ea543fd14"),
        .package(
            url: "https://github.com/g-cqd/AemiJSON.git",
            revision: "5acfd04534fce6244dbd98ad218ec90436f164e7"
        ),
        .package(
            url: "https://github.com/g-cqd/AnalyzerKit.git",
            revision: "03decd25999dafa7a4199388ffb9bf115724ee2e"
        ),
    ],
    targets: [
        .target(
            name: "FCheckCore",
            dependencies: [
                .product(name: "Summaries", package: "AnalyzerKit"),
                .product(name: "Primitives", package: "AnalyzerKit"),
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
                .product(name: "ProjectModel", package: "AnalyzerKit"),
                .product(name: "SourceCorpus", package: "AnalyzerKit"),
                .product(name: "CorpusScan", package: "AnalyzerKit"),
                .product(name: "ControlFlow", package: "AnalyzerKit"),
                .product(name: "AnalyzerConfiguration", package: "AnalyzerKit"),
                .product(name: "ReportSupport", package: "AnalyzerKit"),
                .product(name: "Suppression", package: "AnalyzerKit"),
                .product(name: "AemiJSON", package: "AemiJSON"),
                .product(name: "AemiText", package: "Aemi"),
            ],
            swiftSettings: strictSwiftSettings
        ),
        .executableTarget(
            name: "fcheck",
            dependencies: [
                .product(name: "Summaries", package: "AnalyzerKit"),
                "FCheckCore",
                .product(name: "SwiftParser", package: "swift-syntax"),
                .product(name: "AnalyzerCLI", package: "AnalyzerKit"),
                .product(name: "ProcessSupport", package: "AnalyzerKit"),
                .product(name: "AnalyzerConfiguration", package: "AnalyzerKit"),
                .product(name: "CorpusScan", package: "AnalyzerKit"),
                .product(name: "ProjectModel", package: "AnalyzerKit"),
                .product(name: "ReportSupport", package: "AnalyzerKit"),
                .product(name: "SourceCorpus", package: "AnalyzerKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "AemiIO", package: "Aemi"),
                .product(name: "AemiJSON", package: "AemiJSON"),
            ],
            swiftSettings: strictSwiftSettings
        ),
        .testTarget(
            name: "FCheckCoreTests",
            dependencies: [
                "FCheckCore",
                .product(name: "SwiftParser", package: "swift-syntax"),
                .product(name: "CorpusScan", package: "AnalyzerKit"),
                .product(name: "Summaries", package: "AnalyzerKit"),
                .product(name: "ProjectModel", package: "AnalyzerKit"),
            ],
            exclude: ["Goldens"],
            swiftSettings: strictSwiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
