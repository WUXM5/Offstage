// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Offstage",
    platforms: [.macOS(.v15)],
    products: [.library(name: "OffstagePlacement", targets: ["OffstagePlacement"])],
    // 自动更新
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        // CoreGraphics 的私有类 CGVirtualDisplay 的声明
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay"),
        // 录制核心、ego 窗口操作、和 App 通信的协议
        .target(name: "OffstagePlacement"),
        .target(name: "OffstageKit", dependencies: ["CVirtualDisplay", "OffstagePlacement"], path: "Sources/OffstageKit"),
        // 菜单栏 App（打包时改名成 Offstage）
        .executableTarget(name: "OffstageApp", dependencies: ["OffstageKit", .product(name: "Sparkle", package: "Sparkle")], path: "Sources/OffstageApp"),
        // 给人和 AI agent 用的命令行，放在 App 包里
        .executableTarget(name: "offstage", dependencies: ["OffstageKit"], path: "Sources/offstage"),
        // Verification tool. No host input generator. Never copied into the app bundle.
        .executableTarget(name: "DesktopProbe", dependencies: ["OffstageKit", "OffstagePlacement"], path: "Tests/DesktopProbe"),
        .testTarget(name: "OffstageKitTests", dependencies: ["OffstageKit", "OffstagePlacement"]),
        // Whole tasks on a Mac in memory. Everything runs on one thread there, so it needs a process of its own.
        .testTarget(name: "OffstageFlowTests", dependencies: ["OffstageKit", "OffstagePlacement"]),
        .testTarget(name: "OffstageAppTests", dependencies: ["OffstageApp"]),
    ],
    swiftLanguageModes: [.v5]
)
