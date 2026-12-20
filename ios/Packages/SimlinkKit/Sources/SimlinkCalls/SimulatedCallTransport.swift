import Foundation

/// **仅用于开发**：没有真实 SIP 栈时，借 mock 网关的 `/mock/sip/*` 接口和事件流里的
/// `.mockSIP` 事件走完通话流程，让通话界面现在就能开发和演示。没有任何音频。
///
/// 注册是空操作（立即成功）；静音只记状态。真实环境请换成 SIP 栈适配器。
@MainActor
public final class SimulatedCallTransport: CallTransport {
    public let events: AsyncStream<CallTransportEvent>
    public private(set) var registrationState: TransportRegistrationState = .unregistered
    /// 当前处于静音的 callID。只记状态，没有真实音频。
    public private(set) var mutedCallIDs: Set<String> = []
    /// 最近一次音频会话状态，仅供调试界面显示。
    public private(set) var isAudioSessionActive = false

    private let continuation: AsyncStream<CallTransportEvent>.Continuation
    private let signaling: any MockSIPSignaling
    private let subscriptions = TaskBag()
    /// 已报告过接通 / 结束的通话，mock 的事件和本地确认可能重复，只报一次。
    private var connectedCallIDs: Set<String> = []
    private var endedCallIDs: Set<String> = []

    public init(signaling: any MockSIPSignaling, events source: any GatewayEventSource) {
        self.signaling = signaling
        (events, continuation) = AsyncStream.makeStream()
        let stream = source.subscribe()
        subscriptions.add(Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                if case .mockSIP(let sip) = event { self.handle(sip) }
            }
        })
    }

    deinit {
        continuation.finish()
    }

    // MARK: - CallTransport

    public func register() async throws {
        guard registrationState != .registered else { return }
        setRegistration(.registered)
    }

    public func unregister() async {
        guard registrationState != .unregistered else { return }
        setRegistration(.unregistered)
    }

    public func startCall(to number: String, callID: String) async throws {
        let id = callID.lowercased()
        CallsLog.simulated.info("mock 去电 \(shortID(id), privacy: .public)")
        let record = try await signaling.mockDial(to: number, callID: id)
        // mock 可能直接给出结果（比如对方忙）。
        if let result = record.result { emitEnded(id, cause: Self.cause(for: result)) }
    }

    public func answer(callID: String) async throws {
        let id = callID.lowercased()
        try await signaling.mockAnswer(callID: id)
        // mock 对来电接听不一定再发 answered，本地确认一次。
        emitConnected(id)
    }

    public func end(callID: String, reason: TransportHangupReason) async throws {
        let id = callID.lowercased()
        // 本机结束的不再转发 mock 随后发来的 ended。
        endedCallIDs.insert(id)
        mutedCallIDs.remove(id)
        try await signaling.mockHangup(callID: id)
    }

    public func setMuted(_ muted: Bool, callID: String) {
        let id = callID.lowercased()
        if muted { mutedCallIDs.insert(id) } else { mutedCallIDs.remove(id) }
    }

    public func sendDTMF(_ digits: String, callID: String) async throws {
        try await signaling.mockSendDTMF(callID: callID.lowercased(), digits: digits)
    }

    public func audioSessionDidChange(isActive: Bool) {
        isAudioSessionActive = isActive
    }

    // MARK: - mock 信令

    private func handle(_ event: MockSIPEvent) {
        switch event {
        case .invite(let callID):
            let id = callID.lowercased()
            guard !endedCallIDs.contains(id) else { return }
            continuation.yield(.incomingInvite(callID: id))
        case .ringing(let callID):
            let id = callID.lowercased()
            guard !endedCallIDs.contains(id), !connectedCallIDs.contains(id) else { return }
            continuation.yield(.remoteRinging(callID: id))
        case .answered(let callID):
            emitConnected(callID.lowercased())
        case .ended(let callID, let result):
            emitEnded(callID.lowercased(), cause: result.map(Self.cause(for:)) ?? .remoteHangUp)
        }
    }

    private func emitConnected(_ id: String) {
        guard !endedCallIDs.contains(id), connectedCallIDs.insert(id).inserted else { return }
        continuation.yield(.connected(callID: id))
    }

    private func emitEnded(_ id: String, cause: TransportEndCause) {
        guard endedCallIDs.insert(id).inserted else { return }
        mutedCallIDs.remove(id)
        continuation.yield(.ended(callID: id, cause: cause))
    }

    private func setRegistration(_ newState: TransportRegistrationState) {
        registrationState = newState
        continuation.yield(.registrationChanged(newState))
    }

    /// mock 只给出服务端口径的结果，按 SIP 的含义翻回来。
    static func cause(for result: CallRecord.Result) -> TransportEndCause {
        switch result {
        case .answered, .cancelled: .remoteHangUp
        case .missed: .noAnswer
        case .rejected: .declined
        case .busy: .busy
        case .failed: .failed(localized("对端返回失败"))
        }
    }
}
