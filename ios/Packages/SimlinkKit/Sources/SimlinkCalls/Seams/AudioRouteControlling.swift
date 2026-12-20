import Foundation

/// 音频输出路由控制。app 以后用 `AVAudioSession.overrideOutputAudioPort` 实现。所有调用都在主线程。
@MainActor
public protocol AudioRouteControlling: AnyObject {
    /// 打开或关闭扬声器。失败抛错，`CallManager` 保持原状态。
    func setSpeakerEnabled(_ enabled: Bool) throws
}

/// 什么都不做的默认实现：只让状态机能跑，扬声器状态仅在界面上切换。
@MainActor
public final class NoopAudioRoute: AudioRouteControlling {
    public init() {}
    public func setSpeakerEnabled(_ enabled: Bool) throws {}
}
