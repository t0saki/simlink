import Foundation
import SimlinkCallTransport
import SimlinkCalls
import SimlinkCore
import SimlinkMedia
import os

/// 通话走哪条路。
nonisolated enum CallPath: Hashable, Sendable {
    /// 网关的通话通道（docs/transport.md 第 6 节）：真实网关，有声音。
    case callChannel
    /// Python mock 的假信令（`/mock/sip/*` 加事件流的 `mock.sip`，docs/api.md 第 8 节）：没有声音，开发和界面测试用。
    case mockSignaling

    /// 判定规则：只看网关自己报告的东西，不靠启动参数（真机连 mock 时也要对）。
    /// - 密封配对（配对链接带 `k`）一定是真实网关：mock 只有明文模式（api.md 开头）。
    /// - 明文配对看缓存的 `GET /v1/config`：还带着旧的 `sip` 块、又没有 `media` 块的是 mock
    ///   （真实网关已经取消 `sip`，改报 `media`，api.md 2.5、transport.md 6.5）；其余一律按真实网关。
    /// - 配置还不知道时返回 nil，由调用方决定等一等还是按真实网关处理。
    static func resolve(isSealed: Bool, config: GatewayConfig?) -> CallPath? {
        if isSealed { return .callChannel }
        guard let config else { return nil }
        return config.sip != nil && config.media == nil ? .mockSignaling : .callChannel
    }
}

/// 通话录音的样本来源：通话的音频引擎把双方混好的声音交给 `recordingSink`。设为 nil 停止。
@MainActor
protocol CallRecordingTap: AnyObject {
    var recordingSink: (any RecordingSink)? { get set }
}

extension GatewayCallTransport: CallRecordingTap {}

/// 按网关的能力把每通电话交给通话通道或 mock 的假信令（判定见 `CallPath.resolve`）。
///
/// 两个实现都在创建时建好（都不碰网络），事件流合成一条交给 `CallManager`。每通电话在开始时
/// （`prepareIncoming` / `startCall`，或者先收到了它的事件）记下归谁，之后的接听、挂断、静音、按键都交给同一个实现；
/// 判定结果改变（比如明文配对的配置刚取到）只影响之后开始的电话。
/// 注册状态只转发当前路径那一个实现的，切换路径时补发它最近的状态。
@MainActor
final class CallPathTransport: CallTransport, CallRecordingTap {
    let events: AsyncStream<CallTransportEvent>

    /// 决定新的一通走哪条路。由 `Session` 设置；没设时一律走通话通道。
    var resolvePath: (@MainActor () async -> CallPath)?
    /// 最近一次判定的路径；还没判定过为 nil。
    private(set) var activePath: CallPath?

    private let continuation: AsyncStream<CallTransportEvent>.Continuation
    private let channel: any CallTransport & CallRecordingTap
    private let mock: any CallTransport
    /// 进行中的通话归哪条路，按小写 callID。
    private var owners: [String: CallPath] = [:]
    private var lastRegistration: [CallPath: TransportRegistrationState] = [:]
    private var consumers: [Task<Void, Never>] = []

    private static let log = Logger(subsystem: AppLog.subsystem, category: "call-path")

    init(channel: any CallTransport & CallRecordingTap, mock: any CallTransport) {
        self.channel = channel
        self.mock = mock
        (events, continuation) = AsyncStream.makeStream()
        for (path, transport) in [(CallPath.callChannel, channel as any CallTransport), (.mockSignaling, mock)] {
            let stream = transport.events
            consumers.append(Task { [weak self] in
                for await event in stream {
                    guard let self else { return }
                    self.forward(event, from: path)
                }
            })
        }
    }

    isolated deinit {
        for consumer in consumers { consumer.cancel() }
        continuation.finish()
    }

    /// 这通电话走的路；还没开始过的按最近一次判定。都不知道时为 nil。
    func path(for callID: String) -> CallPath? {
        owners[callID.lowercased()] ?? activePath
    }

    // MARK: - CallRecordingTap

    /// 只有通话通道有声音；mock 的假信令没有音频可录。
    var recordingSink: (any RecordingSink)? {
        get { channel.recordingSink }
        set { channel.recordingSink = newValue }
    }

    // MARK: - CallTransport

    func register() async throws {
        let path = await currentPath()
        try await transport(path).register()
    }

    func unregister() async {
        await mock.unregister()
        await channel.unregister()
    }

    func prepareIncoming(callID: String) async {
        let id = callID.lowercased()
        var path = owners[id]
        if path == nil {
            let resolved = await currentPath()
            // 判定期间可能已经收到这通的事件、记下了归属，以那个为准。
            path = owners[id] ?? resolved
            owners[id] = path
        }
        await transport(path ?? .callChannel).prepareIncoming(callID: id)
    }

    func startCall(to number: String, callID: String) async throws {
        let id = callID.lowercased()
        let path = await currentPath()
        owners[id] = path
        try await transport(path).startCall(to: number, callID: id)
    }

    func answer(callID: String) async throws {
        try await transport(for: callID).answer(callID: callID)
    }

    func end(callID: String, reason: TransportHangupReason) async throws {
        try await transport(for: callID).end(callID: callID, reason: reason)
    }

    func setMuted(_ muted: Bool, callID: String) {
        transport(for: callID).setMuted(muted, callID: callID)
    }

    func sendDTMF(_ digits: String, callID: String) async throws {
        try await transport(for: callID).sendDTMF(digits, callID: callID)
    }

    func audioSessionDidChange(isActive: Bool) {
        channel.audioSessionDidChange(isActive: isActive)
        mock.audioSessionDidChange(isActive: isActive)
    }

    // MARK: - 内部

    private func transport(_ path: CallPath) -> any CallTransport {
        switch path {
        case .callChannel: channel
        case .mockSignaling: mock
        }
    }

    private func transport(for callID: String) -> any CallTransport {
        transport(path(for: callID) ?? .callChannel)
    }

    private func currentPath() async -> CallPath {
        let path = await resolvePath?() ?? .callChannel
        if path != activePath {
            Self.log.info("通话路径：\(String(describing: path), privacy: .public)")
            activePath = path
            if let state = lastRegistration[path] { continuation.yield(.registrationChanged(state)) }
        }
        return path
    }

    private func forward(_ event: CallTransportEvent, from path: CallPath) {
        switch event {
        case .registrationChanged(let state):
            lastRegistration[path] = state
            if path == activePath { continuation.yield(event) }
        case .incomingInvite(let callID), .remoteRinging(let callID), .connected(let callID):
            // 来电的 `.incomingInvite` 可能先于 prepareIncoming 到达（mock 的 `mock.sip` invite）：先到先记。
            let id = callID.lowercased()
            if owners[id] == nil { owners[id] = path }
            continuation.yield(event)
        case .ended(let callID, _):
            owners[callID.lowercased()] = nil
            continuation.yield(event)
        }
    }
}
