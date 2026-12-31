// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ElinkAIBridge",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "ElinkAIBridge", targets: ["ElinkAIBridge"]),
        .executable(name: "ElinkWorkflowService", targets: ["ElinkWorkflowService"]),
    ],
    dependencies: [
        // 固定到这个版本：它含已知安全修复，更新的版本在构建机上编不出来（要装 Metal 工具链）
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.6"),
    ],
    targets: [
        .target(name: "HarnessKit"),
        .target(name: "WorkflowProtocol", dependencies: ["HarnessKit"]),
        .executableTarget(name: "ElinkWorkflowService", dependencies: ["WorkflowProtocol", "HarnessKit"]),
        .executableTarget(name: "ElinkAIBridge",
                          dependencies: ["WorkflowProtocol", "HarnessKit", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .testTarget(name: "ElinkAIBridgeTests", dependencies: ["ElinkAIBridge", "HarnessKit", "WorkflowProtocol"]),
        .testTarget(name: "WorkflowTests", dependencies: ["ElinkWorkflowService", "WorkflowProtocol", "HarnessKit"]),
    ]
)
