// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VDRec",
    platforms: [.macOS(.v15)],
    // 自动更新
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        // CoreGraphics 的私有类 CGVirtualDisplay 的声明
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay"),
        // 录制核心、ego 窗口操作、和 App 通信的协议
        .target(name: "VDRecKit", dependencies: ["CVirtualDisplay"], path: "Sources/VDRecKit"),
        // 菜单栏 App（打包时改名成 VDRec）
        .executableTarget(name: "VDRecApp", dependencies: ["VDRecKit", .product(name: "Sparkle", package: "Sparkle")], path: "Sources/VDRecApp"),
        // 给人和 AI agent 用的命令行，放在 App 包里
        .executableTarget(name: "vdrec", dependencies: ["VDRecKit"], path: "Sources/vdrec"),
        // Verification tool. No host input generator. Never copied into the app bundle.
        .executableTarget(name: "DesktopProbe", dependencies: ["VDRecKit"], path: "Tests/DesktopProbe"),
        .testTarget(name: "VDRecKitTests", dependencies: ["VDRecKit"]),
    ],
    swiftLanguageModes: [.v5]
)
