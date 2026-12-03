// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "QuotaTurtles",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "QuotaTurtlesCore", targets: ["QuotaTurtlesCore"]),
        .executable(name: "QuotaTurtles", targets: ["QuotaTurtles"]),
    ],
    targets: [
        .target(
            name: "QuotaTurtlesCore",
            path: "Sources/QuotaTurtlesCore"
        ),
        .executableTarget(
            name: "QuotaTurtles",
            dependencies: ["QuotaTurtlesCore"],
            path: "Sources/QuotaTurtles"
        ),
        .testTarget(
            name: "QuotaTurtlesCoreTests",
            dependencies: ["QuotaTurtlesCore"],
            path: "Tests/QuotaTurtlesCoreTests"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
