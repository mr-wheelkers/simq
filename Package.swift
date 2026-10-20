// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "simq",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "simq", targets: ["simq"]),
    ],
    targets: [
        .target(name: "SimqCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "simq", dependencies: ["SimqCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(
            name: "SimqCoreTests",
            dependencies: ["SimqCore", "simq"],
            resources: [.copy("Shims")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
