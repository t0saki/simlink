import Foundation

/// 调试深链（`simlink://debug/…`）和 `-pairLink` 启动参数的总开关。
///
/// 这些入口不经确认就能发短信、拨号、解除配对。任何网页或 app 都能打开 `simlink://` 链接，
/// 所以真机上的 Debug 包默认也关着：只有 DEBUG 构建，并且在模拟器上或带了 `-enableDebugLinks YES` 才开。
/// Release 构建里路由代码整个不参与编译。
nonisolated enum DebugLinkGate {
    /// `simlink://debug/…` 的 host。
    static let host = "debug"

    static func isEnabled(isDebugBuild: Bool, isSimulator: Bool, launchFlag: Bool) -> Bool {
        isDebugBuild && (isSimulator || launchFlag)
    }

    /// 当前进程是否打开。
    static var isEnabledForThisProcess: Bool {
        #if DEBUG
        #if targetEnvironment(simulator)
        let isSimulator = true
        #else
        let isSimulator = false
        #endif
        return isEnabled(
            isDebugBuild: true, isSimulator: isSimulator,
            launchFlag: UserDefaults.standard.bool(forKey: "enableDebugLinks"))
        #else
        return false
        #endif
    }
}
