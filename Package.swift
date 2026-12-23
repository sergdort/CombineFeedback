// swift-tools-version:6.1
import CompilerPluginSupport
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
        .library(name: "CombineFeedbackMacros", targets: ["CombineFeedbackMacros"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/pointfreeco/swift-case-paths.git",
            from: Version(1, 0, 0)
        ),
        // From 600, the first major version that parses typed throws. The upper bound is the one of
        // swift-case-paths, so that this package does not narrow the choice of an app more.
        .package(
            url: "https://github.com/swiftlang/swift-syntax",
            "600.0.0"..<"605.0.0"
        ),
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
            dependencies: ["CombineFeedback"],
            exclude: ["README.md"]
        ),
        // It depends on no other target of this package: production protocol modules import it.
        .target(
            name: "CombineFeedbackMacros",
            dependencies: ["CombineFeedbackMacrosPlugin"]
        ),
        .macro(
            name: "CombineFeedbackMacrosPlugin",
            dependencies: [
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ]
        ),
        .testTarget(
            name: "CombineFeedbackTests",
            dependencies: ["CombineFeedback", "CombineFeedbackTest"],
            exclude: ["Info.plist"]
        ),
        .testTarget(
            name: "CombineFeedbackMacrosTests",
            dependencies: [
                "CombineFeedback",
                "CombineFeedbackMacros",
                "CombineFeedbackMacrosPlugin",
                "CombineFeedbackTest",
                .product(name: "SwiftSyntaxMacrosGenericTestSupport", package: "swift-syntax"),
            ],
            swiftSettings: [.define("MOCKING")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
