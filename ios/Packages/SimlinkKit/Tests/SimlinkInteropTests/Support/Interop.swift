import Foundation
import Synchronization
import Testing
@testable import SimlinkCore

// 联调用例的公共部分：对着 `scripts/interop.sh` 起好的 Go 网关（模拟模块）和中转跑。
// 环境变量由脚本导出；缺了就整组跳过（和 MockGatewayIntegrationTests 一样）。
//
// 这份文件在 SimlinkCallTransportTests/Interop/ 里有一份相同的副本（两个测试 target 不能共享源文件），改动时两边一起改。

enum Interop {
    /// 两种配对方式：经中转的密封模式（链接带 `k`），和网关局域网监听上的明文模式。
    enum Mode: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case sealed
        case lan

        var testDescription: String { rawValue }
    }

    static let environment = ProcessInfo.processInfo.environment

    /// 脚本跑起来了（至少给了网关局域网监听的地址）。
    static var isEnabled: Bool { environment["SIMLINK_INTEROP_ADMIN_URL"] != nil }

    /// 网关局域网监听的根地址，带 `-dev-admin` 的 `/admin/*` 控制接口也在这里。
    static var adminURL: URL {
        URL(string: environment["SIMLINK_INTEROP_ADMIN_URL"] ?? "http://127.0.0.1:9")!
    }

    /// 测试用的号码（同一个号码到处用，网关日志里不应出现它的明文）。
    static let number = "+8613800138000"

    // MARK: - 管理接口

    struct AdminResponse: Sendable {
        let status: Int
        let data: Data

        var object: [String: Any] {
            (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        }
    }

    static func admin(_ method: String, _ path: String, json: [String: any Sendable]? = nil) async throws -> AdminResponse {
        var request = URLRequest(url: URL(string: adminURL.absoluteString + path)!)
        request.httpMethod = method
        request.timeoutInterval = 15
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        return AdminResponse(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
    }

    /// 新的一次性配对链接。`POST /admin/pair` 默认给经中转的密封链接，`?mode=lan` 给局域网明文链接。
    static func freshLink(_ mode: Mode) async throws -> String {
        let r = try await admin("POST", mode == .lan ? "/admin/pair?mode=lan" : "/admin/pair")
        let link = try #require(r.object["link"] as? String, "POST /admin/pair → \(r.status)")
        return link
    }

    private static let scriptLinksUsed = Mutex<Set<Mode>>([])

    /// 脚本用 `simlink-gateway pair` 打印的链接（只能用一次）；已经用过或没有时现取一条。
    static func scriptLinkOrFresh(_ mode: Mode) async throws -> String {
        let key = mode == .sealed ? "SIMLINK_INTEROP_SEALED_LINK" : "SIMLINK_INTEROP_LAN_LINK"
        let first = scriptLinksUsed.withLock { $0.insert(mode).inserted }
        if first, let link = environment[key], !link.isEmpty { return link }
        return try await freshLink(mode)
    }

    static func pair(_ mode: Mode, name: String = "interop") async throws -> Credentials {
        let link = try PairingLink(string: try await freshLink(mode))
        #expect(link.isSealed == (mode == .sealed))
        return try await Pairing.pair(link: link, deviceName: name)
    }

    /// 模拟模块收到一条短信（长的按多段送进来，`reverse` 时倒序）。返回段数。
    @discardableResult
    static func injectSMS(from: String, body: String, reverse: Bool = false) async throws -> Int {
        let r = try await admin("POST", "/admin/sms", json: ["from": from, "body": body, "reverse": reverse])
        try #require(r.status == 200, "POST /admin/sms → \(r.status) \(String(decoding: r.data, as: UTF8.self))")
        return r.object["parts"] as? Int ?? 0
    }

    /// 模拟模块来电，返回网关建好的通话记录的 id。`ringSeconds` 是真实秒数（网关按 time_scale 换算）。
    static func ringIncoming(from: String = number, ringSeconds: Double = 30) async throws -> String {
        let r = try await admin("POST", "/admin/call", json: ["from": from, "ring_seconds": ringSeconds])
        try #require(r.status == 200, "POST /admin/call → \(r.status) \(String(decoding: r.data, as: UTF8.self))")
        return try #require(r.object["id"] as? String)
    }

    /// 对方挂断模块上的当前通话。
    static func remoteHangUp(_ callID: String) async throws {
        let r = try await admin("POST", "/admin/calls/\(callID)/end")
        try #require(r.status == 200 || r.status == 202, "POST /admin/calls/…/end → \(r.status)")
    }

    struct SimState: Sendable {
        var sent: [(to: String, text: String, parts: Int)]
        var dtmf: String
    }

    /// 模拟模块被要求做过的事：发出的短信、收到的 DTMF。
    static func simState() async throws -> SimState {
        let o = try await admin("GET", "/admin/sim").object
        let sent = (o["sent"] as? [[String: Any]] ?? []).map {
            (to: $0["to"] as? String ?? "", text: $0["text"] as? String ?? "", parts: $0["parts"] as? Int ?? 0)
        }
        return SimState(sent: sent, dtmf: o["dtmf"] as? String ?? "")
    }

    /// 最近的推送结果（网关的格式：每次投递一条，`kind`、`type`、`ref`、`device_id`……，不含负载）。
    static func pushes() async throws -> [[String: Any]] {
        try await admin("GET", "/admin/pushes").object["pushes"] as? [[String: Any]] ?? []
    }

    // MARK: - 控制脚本（重启网关、看状态）

    static var hasControl: Bool { environment["SIMLINK_INTEROP_CTL"] != nil }

    /// 运行 `$SIMLINK_INTEROP_CTL <args>`，返回标准输出。
    @discardableResult
    static func control(_ args: String...) async throws -> String {
        let path = try #require(environment["SIMLINK_INTEROP_CTL"], "需要 scripts/interop.sh 导出的 SIMLINK_INTEROP_CTL")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        try #require(status == 0, "\(path) \(args.joined(separator: " ")) 退出码 \(status)")
        return output
    }

    /// 网关管理 socket 上的 `/admin/status`（经控制脚本的 `status`）。
    static func gatewayStatus() async throws -> [String: Any] {
        let text = try await control("status")
        return (try JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    // MARK: - 互斥

    /// 联调用例共用一个网关、一个模拟模块（同一时刻只能有一通电话，还会被重启）：跨测试 target 串行执行。
    /// 用 `flock`：同一进程里不同的打开文件描述也互斥，并行跑的其他 target 会在这里等。
    static func exclusively<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async throws -> T {
        let path = NSTemporaryDirectory() + "simlink-interop.lock"
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        try #require(fd >= 0, "打不开锁文件 \(path)")
        defer { close(fd) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        defer { flock(fd, LOCK_UN) }
        return try await body()
    }

    // MARK: - 等待

    /// 轮询直到条件成立，最多 `timeout`。超时记一条 Issue 并返回 false。
    @discardableResult
    static func eventually(
        _ description: String,
        timeout: Duration = .seconds(10),
        isolation: isolated (any Actor)? = #isolation,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () async throws -> Bool
    ) async rethrows -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        if try await condition() { return true }
        Issue.record("等待的条件没有成立：\(description)", sourceLocation: sourceLocation)
        return false
    }

    /// 从 `cursor` 一直拉到没有更多，返回所有事件和最后的游标。
    static func syncAll(_ client: any GatewayClient, from cursor: String) async throws -> ([SequencedEvent], String) {
        var cursor = cursor
        var events: [SequencedEvent] = []
        while true {
            let page = try await client.sync(since: cursor, limit: 200)
            events += page.events
            cursor = page.next
            if !page.hasMore { return (events, cursor) }
        }
    }
}

/// 把事件流的事件收进数组，测试里按条件等。
final class EventRecorder: Sendable {
    private final class Store: Sendable {
        let events = Mutex<[GatewayEvent]>([])
    }

    private let store = Store()
    private let task: Task<Void, Never>

    init(_ source: any GatewayEventSource) {
        let stream = source.subscribe()
        task = Task { [store] in
            for await e in stream {
                store.events.withLock { $0.append(e) }
            }
        }
    }

    deinit {
        task.cancel()
    }

    var all: [GatewayEvent] { store.events.withLock { $0 } }
    var count: Int { store.events.withLock { $0.count } }

    /// 等 `after` 之后出现满足条件的事件（`after` 是之前 `count` 的值）。
    func wait(
        after index: Int = 0,
        timeout: Duration = .seconds(10),
        _ description: String,
        isolation: isolated (any Actor)? = #isolation,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ match: (GatewayEvent) -> Bool
    ) async -> GatewayEvent? {
        let deadline = ContinuousClock.now + timeout
        repeat {
            let found = store.events.withLock { list in list.dropFirst(index).first(where: match) }
            if let found { return found }
            try? await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        Issue.record("事件流里没等到：\(description)", sourceLocation: sourceLocation)
        return nil
    }
}

extension GatewayEventStream.Configuration {
    /// 联调用：断线后很快重连（网关重启、撤销设备的用例要看重连）。
    static let interop = GatewayEventStream.Configuration(
        initialBackoff: .milliseconds(200), maxBackoff: .seconds(1), jitter: 0
    )
}
