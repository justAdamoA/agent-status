// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AgentStatus",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "AgentStatusCore", targets: ["AgentStatusCore"]),
        .executable(name: "AgentStatusApp", targets: ["AgentStatusApp"]),
        .executable(name: "agent-status", targets: ["agent-status-cli"])
    ],
    targets: [
        .target(
            name: "AgentStatusCore",
            path: "Sources/AgentStatusCore"
        ),
        .executableTarget(
            name: "AgentStatusApp",
            dependencies: ["AgentStatusCore"],
            path: "Sources/AgentStatusApp"
        ),
        .executableTarget(
            name: "agent-status-cli",
            dependencies: ["AgentStatusCore"],
            path: "Sources/agent-status-cli"
        ),
        .testTarget(
            name: "AgentStatusCoreTests",
            dependencies: ["AgentStatusCore"],
            path: "Tests/AgentStatusCoreTests"
        )
    ]
)
