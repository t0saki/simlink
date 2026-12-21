import Foundation

/// 通话通道底下的一条 WebSocket（只收发二进制消息）。真机上是 `NWCallSocket`，测试里换成脚本化的假实现。
///
/// 约定：
/// - 所有回调都在创建时给的那条串行队列上发生（`CallSocketFactory.makeSocket(…, queue:)`），
///   调用方（`CallLink`）也只在这条队列上调用它的方法。实现不需要再加锁。
/// - `start` 只调一次。`close` 之后不再有回调。
/// - `send` 按调用顺序上线路；`completion` 在数据交给网络栈之后（或失败时）调用，同样在那条队列上。
public protocol CallSocket: AnyObject, Sendable {
    func start(_ handler: @escaping @Sendable (CallSocketEvent) -> Void)
    func send(_ message: Data, completion: (@Sendable ((any Error)?) -> Void)?)
    /// 发关闭帧（`code`，1000 是正常关闭）然后断开。
    func close(code: UInt16)
}

/// `CallSocket` 报告的事情。
public enum CallSocketEvent: Sendable {
    /// WebSocket 握手完成，可以收发了。
    case ready
    /// 收到一条二进制消息。
    case message(Data)
    /// 连接结束：对方发了关闭帧（带关闭码），或者连接失败、断开（`code` 为 nil）。之后不会再有事件。
    case closed(code: UInt16?, reason: String)
    /// 当前路径还能不能用（Network.framework 的 viability）。
    case viabilityChanged(Bool)
    /// 有了更好的路径（比如从蜂窝回到了 Wi-Fi）。
    case betterPathAvailable
}

/// 造 `CallSocket` 的工厂。`headers` 加在 WebSocket 升级请求上（明文模式的 `Authorization`）。
public protocol CallSocketFactory: Sendable {
    func makeSocket(url: URL, headers: [String: String], queue: DispatchQueue) -> any CallSocket
}

/// 真机用的工厂：Network.framework。
public struct NWCallSocketFactory: CallSocketFactory {
    public init() {}

    public func makeSocket(url: URL, headers: [String: String], queue: DispatchQueue) -> any CallSocket {
        NWCallSocket(url: url, headers: headers, queue: queue)
    }
}
