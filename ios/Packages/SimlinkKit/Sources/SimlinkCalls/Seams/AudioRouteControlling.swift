import Foundation

/// 音频输出路由控制。所有调用都在主线程。
///
/// 音频会话的类别、模式由将来的 SIP 栈统一配置；这里只接收 CallKit 激活 / 失效的通知和扬声器开关，
/// 不自己配置 `AVAudioSession`，免得和 SIP 栈打架。
@MainActor
public protocol AudioRouteControlling: AnyObject {
    /// 打开或关闭扬声器。失败抛错，`CallManager` 保持原状态。
    func setSpeakerEnabled(_ enabled: Bool) throws
    /// 系统音频会话激活或失效（CallKit 的 didActivate / didDeactivate）。
    func audioSessionDidChange(isActive: Bool)
}

/// 什么都不做的默认实现：只让状态机能跑，扬声器状态仅在界面上切换。
@MainActor
public final class NoopAudioRoute: AudioRouteControlling {
    public init() {}
    public func setSpeakerEnabled(_ enabled: Bool) throws {}
    public func audioSessionDidChange(isActive: Bool) {}
}
