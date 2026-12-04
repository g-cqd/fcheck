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
        .package(url: "https://github.com/apple/swift-system.git", exact: "1.9.0"),
        .package(
            url: "https://github.com/g-cqd/AemiJSON.git",
            revision: "18284aa504600bc8d15a9bc85375d795748d2469"
        ),
        .package(
            url: "https://github.com/g-cqd/AnalyzerKit.git",
            revision: "6197ceda224ab264d63d495e8f72feeeb8ed5326"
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
                .product(name: "SystemPackage", package: "swift-system"),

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
