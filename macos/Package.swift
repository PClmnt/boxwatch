// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "BoxWatch",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "BoxWatch", targets: ["BoxWatch"])
    ],
    targets: [
        .executableTarget(
            name: "BoxWatch",
            path: "Sources/BoxWatch"
        )
    ]
)
