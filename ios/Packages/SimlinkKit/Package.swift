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
        .library(name: "SimlinkMedia", targets: ["SimlinkMedia"]),
        .library(name: "SimlinkCallTransport", targets: ["SimlinkCallTransport"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        // 模型、网关 HTTP/SSE 客户端、配对、文本工具。无第三方依赖。
        .target(name: "SimlinkCore", resources: [.process("Resources")]),
        // 通话状态机与传输层抽象（通话通道、CallKit 都接在这里的协议后面）。
        .target(name: "SimlinkCalls", dependencies: ["SimlinkCore"], resources: [.process("Resources")]),
        // 本地 SQLite（GRDB）、增量同步引擎、发件箱。
        .target(
            name: "SimlinkStore",
            dependencies: ["SimlinkCore", .product(name: "GRDB", package: "GRDB.swift")],
            resources: [.process("Resources")]
        ),
        // 通话的实时音频：μ-law、抖动缓冲、环形缓冲、语音处理音频单元、录音混音。
        // 不依赖其他 target，也不设默认 actor 隔离：音频线程上的代码不能落在主 actor 上。
        .target(name: "SimlinkMedia"),
        // 通话通道（docs/transport.md 第 6 节）：一通电话一条 WebSocket（Network.framework），
        // 信令接 SimlinkCalls 的 `CallTransport`，音频接 SimlinkMedia 的 `VoiceEngine`。
        // 同样不设默认 actor 隔离：逐帧的加解密和收发在通道自己的串行队列上，不经过主 actor。
        .target(name: "SimlinkCallTransport", dependencies: ["SimlinkCore", "SimlinkCalls", "SimlinkMedia"]),
        .testTarget(name: "SimlinkCoreTests", dependencies: ["SimlinkCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "SimlinkCallsTests", dependencies: ["SimlinkCalls"]),
        .testTarget(name: "SimlinkStoreTests", dependencies: ["SimlinkStore"]),
        .testTarget(name: "SimlinkMediaTests", dependencies: ["SimlinkMedia"]),
        .testTarget(
            name: "SimlinkCallTransportTests",
            dependencies: ["SimlinkCallTransport", "SimlinkCore", "SimlinkCalls", "SimlinkMedia"]
        ),
        // 对着真的 Go 网关和中转跑的联调用例（scripts/interop.sh 起服务、导出环境变量；没有时全部跳过）。
        // 通话的联调用例在 SimlinkCallTransportTests/Interop/。
        .testTarget(name: "SimlinkInteropTests", dependencies: ["SimlinkCore", "SimlinkStore"]),
    ],
    swiftLanguageModes: [.v6]
)
