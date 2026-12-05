// swift-tools-version:5.9
import PackageDescription

// Shared by the Mac menu bar app and the watch app (both link it from Watch/WatchPointer.xcodeproj).
// The apps themselves are built with xcodebuild; this package holds the protocol, crypto and its tests.
let package = Package(
    name: "WatchPointerCore",
    platforms: [.macOS(.v14), .watchOS(.v10)],
    products: [
        .library(name: "WatchPointerCore", targets: ["WatchPointerCore"]),
    ],
    targets: [
        .target(name: "WatchPointerCore"),
        .testTarget(name: "WatchPointerCoreTests", dependencies: ["WatchPointerCore"]),
    ]
)
