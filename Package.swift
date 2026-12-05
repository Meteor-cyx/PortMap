// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PortMap",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "PortMap", targets: ["PortMap"])
    ],
    targets: [
        .executableTarget(
            name: "PortMap",
            path: "Sources/PortMap",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        )
    ]
)
