import SwiftUI

@main
struct SimlinkApp: App {
    /// 进程级的对象（AppModel、推送、CallKit）都由它在 didFinishLaunching 里建好。
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            // 作为单元测试的宿主时不启动：免得读模拟器里的凭据、连网关，干扰测试。
            if CallUIMode.isTestHost {
                Color.clear
            } else {
                RootView()
                    .environment(delegate.app)
                    .environment(delegate.app.navigation)
                    .environment(delegate.app.peers)
                    .environment(delegate.push)
            }
        }
    }
}
