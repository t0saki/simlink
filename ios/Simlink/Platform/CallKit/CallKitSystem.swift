import AVFAudio
import CallKit
import Foundation
import os

// 真实的 CXProvider / CXCallController。只做类型转换和线程约束，逻辑都在 `CallKitCallUI`。
// 代理和回调队列都指定为主队列，所以回调里可以直接 `MainActor.assumeIsolated`。

@MainActor
final class SystemCallKitProvider: NSObject, CallKitProviding {
    private let provider: CXProvider
    /// 动作的执行者。弱引用：适配器持有 provider，反过来不能再强引用。
    weak var handler: CallKitCallUI?

    override init() {
        let configuration = CXProviderConfiguration()
        // 模块同一时刻只能有一通电话：没有呼叫等待、没有三方通话。
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportsVideo = false
        configuration.supportedHandleTypes = [.phoneNumber]
        configuration.includesCallsInRecents = true
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    func reportNewIncomingCall(
        with uuid: UUID, update: CallKitCallUpdate, completion: @escaping @MainActor (CallKitFailure?) -> Void
    ) {
        provider.reportNewIncomingCall(with: uuid, update: Self.cxUpdate(update)) { error in
            let failure = error.map(CallKitFailure.init)
            MainActor.assumeIsolated { completion(failure) }
        }
    }

    func reportCall(with uuid: UUID, updated update: CallKitCallUpdate) {
        provider.reportCall(with: uuid, updated: Self.cxUpdate(update))
    }

    func reportCall(with uuid: UUID, endedAt date: Date?, reason: CXCallEndedReason) {
        provider.reportCall(with: uuid, endedAt: date, reason: reason)
    }

    func reportOutgoingCall(with uuid: UUID, startedConnectingAt date: Date?) {
        provider.reportOutgoingCall(with: uuid, startedConnectingAt: date)
    }

    func reportOutgoingCall(with uuid: UUID, connectedAt date: Date?) {
        provider.reportOutgoingCall(with: uuid, connectedAt: date)
    }

    static func cxUpdate(_ update: CallKitCallUpdate) -> CXCallUpdate {
        let cx = CXCallUpdate()
        cx.remoteHandle = update.handle.map { CXHandle(type: .phoneNumber, value: $0) }
        cx.localizedCallerName = update.callerName
        cx.hasVideo = false
        cx.supportsHolding = false
        cx.supportsGrouping = false
        cx.supportsUngrouping = false
        cx.supportsDTMF = true
        return cx
    }

    private func perform(_ action: CallKitProviderAction, _ cxAction: CXAction) {
        let responder = CallKitActionResponder(fulfill: { cxAction.fulfill() }, fail: { cxAction.fail() })
        guard let handler else {
            responder.fail()
            return
        }
        handler.perform(action, actionID: cxAction.uuid, responder: responder)
    }
}

// 代理队列指定为主队列；@preconcurrency 让这些方法在主线程隔离下执行，并由运行时检查确实在主线程。
extension SystemCallKitProvider: @preconcurrency CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        handler?.providerDidReset()
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        perform(.start(action.callUUID), action)
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        perform(.answer(action.callUUID), action)
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        perform(.end(action.callUUID), action)
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        perform(.setMuted(action.callUUID, action.isMuted), action)
    }

    func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        perform(.playDTMF(action.callUUID, action.digits), action)
    }

    func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        perform(.unsupported, action)
    }

    func provider(_ provider: CXProvider, perform action: CXSetGroupCallAction) {
        perform(.unsupported, action)
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        handler?.actionTimedOut(actionID: action.uuid)
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        handler?.audioSessionDidActivate()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        handler?.audioSessionDidDeactivate()
    }
}

@MainActor
final class SystemCallKitController: CallKitControlling {
    private let controller = CXCallController(queue: .main)

    func request(_ request: CallKitRequest, completion: @escaping @MainActor (CallKitFailure?) -> Void) {
        controller.request(CXTransaction(action: Self.action(for: request))) { error in
            let failure = error.map(CallKitFailure.init)
            MainActor.assumeIsolated { completion(failure) }
        }
    }

    private static func action(for request: CallKitRequest) -> CXAction {
        switch request {
        case .start(let uuid, let handle):
            let action = CXStartCallAction(call: uuid, handle: CXHandle(type: .phoneNumber, value: handle))
            action.isVideo = false
            return action
        case .answer(let uuid):
            return CXAnswerCallAction(call: uuid)
        case .end(let uuid):
            return CXEndCallAction(call: uuid)
        case .setMuted(let uuid, let muted):
            return CXSetMutedCallAction(call: uuid, muted: muted)
        }
    }
}

extension CallKitCallUI {
    /// 真机用的实例：接上真实的 CXProvider 和 CXCallController。
    static func live() -> CallKitCallUI {
        let provider = SystemCallKitProvider()
        let adapter = CallKitCallUI(
            provider: provider, controller: SystemCallKitController(),
            prepareAudioSession: {
                do {
                    try SystemAudioSessionBackend.configureCallCategory()
                } catch {
                    AppLog.audio.error("报告通话前配置音频会话失败：\((error as NSError).code, privacy: .public)")
                }
            }
        )
        provider.handler = adapter
        return adapter
    }
}
