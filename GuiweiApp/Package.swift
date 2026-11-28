// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "Guiwei",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.0"),
    ],
    targets: [
        .binaryTarget(name: "llama", path: "../vendor/llama.xcframework"),
        .target(name: "CLlamaBridge", dependencies: ["llama"], path: "Sources/CLlamaBridge"),
        .target(name: "FilewiseCore", path: "Sources/FilewiseCore"),
        .executableTarget(
            name: "Guiwei",
            dependencies: ["CLlamaBridge", "FilewiseCore", .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/Guiwei",
            linkerSettings: [.linkedFramework("NetFS"), .linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "fw",
            dependencies: ["FilewiseCore"],
            path: "Sources/FWCLI"
        ),
        .executableTarget(
            name: "filewise-mcp",
            dependencies: ["FilewiseCore"],
            path: "Sources/FilewiseMCP"
        ),
        .testTarget(
            name: "GuiweiTests",
            dependencies: ["Guiwei", "FilewiseCore"],
            path: "Tests/GuiweiTests"
        ),
    ]
)
