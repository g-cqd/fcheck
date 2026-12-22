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
        .library(name: "FCheckContracts", targets: ["FCheckContracts"]),
        .executable(name: "fcheck", targets: ["fcheck"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "604.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/g-cqd/Aemi.git", from: "0.1.14"),
        .package(
            url: "https://github.com/g-cqd/AemiJSON.git",
            from: "0.2.12"
        ),
        .package(
            url: "https://github.com/g-cqd/AnalyzerKit.git",
            revision: "b1d3bdbd3cca07d806fd57a6768e751652b1bb77"
        ),
        .package(
            url: "https://github.com/g-cqd/AemiFormal.git",
            from: "1.1.20"
        ),
        .package(
            url: "https://github.com/g-cqd/Contracts.git",
            from: "0.2.8"
        ),
    ],
    targets: [
        .target(
            name: "FCheckContracts",
            dependencies: [
                .product(name: "Contracts", package: "Contracts")
            ],
            swiftSettings: strictSwiftSettings
        ),
        .target(
            name: "FCheckCore",
            dependencies: [
                "FCheckContracts",
                .product(name: "Summaries", package: "AnalyzerKit"),
                .product(name: "Primitives", package: "AnalyzerKit"),
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
                .product(name: "SwiftOperators", package: "swift-syntax"),
                .product(name: "ProjectModel", package: "AnalyzerKit"),
                .product(name: "SourceCorpus", package: "AnalyzerKit"),
                .product(name: "CorpusScan", package: "AnalyzerKit"),
                .product(name: "ControlFlow", package: "AnalyzerKit"),
                .product(name: "AnalyzerConfiguration", package: "AnalyzerKit"),
                .product(name: "ReportSupport", package: "AnalyzerKit"),
                .product(name: "Suppression", package: "AnalyzerKit"),
                .product(name: "AemiJSON", package: "AemiJSON"),
                .product(name: "AemiText", package: "Aemi"),
                .product(name: "FormalSupport", package: "AemiFormal"),
                .product(name: "FormalSAT", package: "AemiFormal"),
                .product(name: "LeanKernel", package: "AemiFormal"),
                .product(name: "TLACore", package: "AemiFormal"),
                .product(name: "TLC", package: "AemiFormal"),
                .product(name: "Symbolic", package: "AemiFormal"),
                .product(name: "PlusCal", package: "AemiFormal"),
                .product(name: "TLAPS", package: "AemiFormal"),
                .product(name: "FormalPlugin", package: "AemiFormal"),
                .product(name: "FormalLSP", package: "AemiFormal"),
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
