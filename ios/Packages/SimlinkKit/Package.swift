// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SimlinkKit",
    // 简体中文是源语言（String Catalog 的 key 就是中文原文），另有英文；用哪种由 `AppLanguage` 决定。
    defaultLocalization: "zh-Hans",
    platforms: [.iOS("27.0"), .macOS(.v15)],
    products: [
        .library(name: "SimlinkCore", targets: ["SimlinkCore"]),
        .library(name: "SimlinkCalls", targets: ["SimlinkCalls"]),
        .library(name: "SimlinkStore", targets: ["SimlinkStore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        // 模型、网关 HTTP/SSE 客户端、配对、文本工具。无第三方依赖。
        .target(name: "SimlinkCore", resources: [.process("Resources")]),
        // 通话状态机与传输层抽象（SIP 栈、CallKit 都接在这里的协议后面）。
        .target(name: "SimlinkCalls", dependencies: ["SimlinkCore"], resources: [.process("Resources")]),
        // 本地 SQLite（GRDB）、增量同步引擎、发件箱。
        .target(
            name: "SimlinkStore",
            dependencies: ["SimlinkCore", .product(name: "GRDB", package: "GRDB.swift")],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "SimlinkCoreTests", dependencies: ["SimlinkCore"]),
        .testTarget(name: "SimlinkCallsTests", dependencies: ["SimlinkCalls"]),
        .testTarget(name: "SimlinkStoreTests", dependencies: ["SimlinkStore"]),
    ],
    swiftLanguageModes: [.v6]
)
