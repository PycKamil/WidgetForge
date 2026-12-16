// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WidgetForgeKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "WidgetForgeKit", targets: ["WidgetForgeKit"]),
        .executable(name: "widgetforge", targets: ["widgetforge"]),
    ],
    targets: [
        .target(name: "WidgetForgeKit", path: "Sources/WidgetForgeKit"),
        .executableTarget(
            name: "widgetforge",
            dependencies: ["WidgetForgeKit"],
            path: "Sources/widgetforge"
        ),
        .testTarget(
            name: "WidgetForgeKitTests",
            dependencies: ["WidgetForgeKit"],
            path: "Tests/WidgetForgeKitTests",
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
