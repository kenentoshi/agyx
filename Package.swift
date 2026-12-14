// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "agyx",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ],
    targets: [
        .target(name: "AgyxCore"),
        .executableTarget(name: "agyx", dependencies: ["AgyxCore"]),
        .executableTarget(
            name: "AgyxApp",
            dependencies: ["AgyxCore", .product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [
                // Sparkle.framework is copied into Agyx.app/Contents/Frameworks by scripts/package.sh.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        .testTarget(name: "AgyxCoreTests", dependencies: ["AgyxCore"]),
    ]
)
