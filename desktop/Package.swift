// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "wisprM",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "WisprCore", targets: ["WisprCore"]),
        .executable(name: "wisprM", targets: ["WisprM"]),
        .executable(name: "WisprParakeetWorker", targets: ["WisprParakeetWorker"])
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.17.7", traits: [])
    ],
    targets: [
        .target(name: "WisprCore"),
        .executableTarget(name: "WisprM", dependencies: ["WisprCore"], linkerSettings: [
            .linkedFramework("AppKit"), .linkedFramework("AVFoundation"), .linkedFramework("Carbon"),
            .linkedFramework("Security"), .linkedFramework("ServiceManagement")
        ]),
        .executableTarget(name: "WisprCheck", dependencies: ["WisprCore"], path: "Tools/WisprCheck"),
        .executableTarget(name: "WisprParakeetWorker", dependencies: ["WisprCore",
            .product(name: "FluidAudio", package: "FluidAudio")], path: "Tools/ParakeetWorker"),
        .testTarget(name: "WisprCoreTests", dependencies: ["WisprCore"]),
        .testTarget(name: "WisprMTests", dependencies: ["WisprM"]),
        .testTarget(name: "ParakeetWorkerTests", dependencies: ["WisprParakeetWorker"])
    ],
    swiftLanguageModes: [.v5]
)
