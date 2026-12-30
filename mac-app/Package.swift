// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ElinkAIBridge",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "ElinkAIBridge", targets: ["ElinkAIBridge"])],
    dependencies: [
        // 固定到这个版本：它含已知安全修复，更新的版本在构建机上编不出来（要装 Metal 工具链）
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.6"),
    ],
    targets: [
        .executableTarget(name: "ElinkAIBridge",
                          dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")]),
        .testTarget(name: "ElinkAIBridgeTests", dependencies: ["ElinkAIBridge"]),
    ]
)
