import Foundation
import PushKit
import SimlinkCalls
import SimlinkCore

/// PushKit 的入口。必须在进程启动时（didFinishLaunching）建好并设好代理：
/// VoIP 推送可能在后台冷启动 app，那时没有任何界面，推送会马上投递给这里。
@MainActor
final class VoIPPushRegistrar: NSObject {
    private let registry = PKPushRegistry(queue: .main)
    private let coordinator: VoIPPushCoordinator
    private let onToken: @MainActor (Data?) -> Void
    /// 每条推送处理完（PushKit 完成回调之前）调用。
    var onPushHandled: (@MainActor () -> Void)?

    init(coordinator: VoIPPushCoordinator, onToken: @escaping @MainActor (Data?) -> Void) {
        self.coordinator = coordinator
        self.onToken = onToken
        super.init()
        // 头文件要求先设代理，再改 desiredPushTypes。
        registry.delegate = self
    }

    /// 已配对（或还不知道是否配对）时要 VoIP 推送；解除配对后不要：
    /// 网关没删掉 token 的话（解除时连不上），推送会一直把 app 叫起来补报一通再挂掉。
    func setEnabled(_ enabled: Bool) {
        registry.desiredPushTypes = enabled ? [.voIP] : []
    }

    /// 系统缓存的 token，启动时先拿一次（回调不一定每次启动都来）。
    var cachedToken: Data? { registry.pushToken(for: .voIP) }
}

// 注册表的队列是主队列；@preconcurrency 让代理方法在主线程隔离下执行，并由运行时检查确实在主线程。
extension VoIPPushRegistrar: @preconcurrency PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        onToken(pushCredentials.token)
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        guard type == .voIP else { return }
        onToken(nil)
    }

    func pushRegistry(
        _ registry: PKPushRegistry,
        didReceiveIncomingVoIPPushWith payload: PKPushPayload,
        metadata: PKVoIPPushMetadata,
        withCompletionHandler completion: @escaping () -> Void
    ) {
        // 整个处理（含必须的 CallKit 报告）在这次调用里同步发出，completion 等处理完再调。
        coordinator.handle(VoIPCallPush.parse(payload.dictionaryPayload), mustReport: metadata.mustReport) { [weak self] in
            self?.onPushHandled?()
            completion()
        }
    }
}
