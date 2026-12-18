// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Daystride",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Daystride", targets: ["Daystride"])],
    targets: [
        .executableTarget(
            name: "Daystride",
            path: "Daystride",
            resources: [.process("Assets.xcassets")]
        ),
        .testTarget(name: "DaystrideTests", dependencies: ["Daystride"], path: "DaystrideTests")
    ],
    swiftLanguageModes: [.v5]
)
