// swift-tools-version:6.0
import PackageDescription

// The tests of every kind a Swift test file may hold, for `scripts/ci/swift-tests-check.exs`.
let package = Package(
    name: "SwiftTests",
    targets: [
        .target(name: "Core"),
        .testTarget(name: "CoreTests", dependencies: ["Core"]),
    ]
)
