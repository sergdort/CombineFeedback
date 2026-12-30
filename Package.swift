// swift-tools-version:6.1
import PackageDescription

let package = Package(
    name: "CombineFeedback",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .tvOS(.v18),
        .watchOS(.v11)
    ],
    products: [
        .library(name: "CombineFeedback", targets: ["CombineFeedback"]),
        .library(name: "CombineFeedbackTest", targets: ["CombineFeedbackTest"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/pointfreeco/swift-case-paths.git",
            from: Version(1, 0, 0)
        ),
        .package(
            url: "https://github.com/pointfreeco/xctest-dynamic-overlay",
            from: Version(1, 2, 2)
        )
    ],
    targets: [
        .target(
            name: "CombineFeedback",
            dependencies: [
                .product(name: "CasePaths", package: "swift-case-paths")
            ],
            exclude: ["Info.plist"]
        ),
        .target(
            name: "CombineFeedbackTest",
            dependencies: [
                "CombineFeedback",
                .product(name: "IssueReporting", package: "xctest-dynamic-overlay")
            ],
            exclude: ["README.md"]
        ),
        .testTarget(
            name: "CombineFeedbackTests",
            dependencies: ["CombineFeedback", "CombineFeedbackTest"],
            exclude: ["Info.plist"]
        )
    ],
    swiftLanguageModes: [.v6]
)
