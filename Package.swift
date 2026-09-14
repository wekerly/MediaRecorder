// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MediaRecorder",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "MediaRecorder", targets: ["MediaRecorder"])
    ],
    targets: [
        .executableTarget(
            name: "MediaRecorder",
            path: "Sources/MediaRecorder",
            cSettings: [
                .unsafeFlags(["-IVendor/lame/include"]),
            ],
            linkerSettings: [
                .unsafeFlags(["-LVendor/lame/lib", "-lmp3lame"]),
            ]
        )
    ]
)
