import SwiftUI

@main
struct SimlinkApp: App {
    @State private var app = AppModel()

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            // 作为单元测试的宿主时不启动：免得读模拟器里的凭据、连网关，干扰测试。
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                Color.clear
            } else {
                root
            }
            #else
            root
            #endif
        }
    }

    private var root: some View {
        RootView()
            .environment(app)
            .environment(app.navigation)
            .environment(app.peers)
    }
}
