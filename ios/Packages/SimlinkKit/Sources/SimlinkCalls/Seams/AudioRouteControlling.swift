import Foundation

/// 音频输出路由控制。所有调用都在主线程。
///
/// app 里的实现（`CallAudioSession`）在通话开始时把 `AVAudioSession` 配成通话用的类别和模式，
/// 负责扬声器开关和输出路由的观察；CallKit 模式下会话由系统激活，这里只接收激活 / 失效的通知。
/// 以后接 linphone 时，语音的采集和播放由它接管，这个实现只保留类别配置和路由。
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
