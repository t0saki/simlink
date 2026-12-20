import Foundation

/// 来电由谁振铃：真机用 CallKit，模拟器和单元测试宿主用 app 自己的界面。
///
/// PushKit 在模拟器上不工作，现有界面测试也依赖 app 内的来电界面，所以模拟器上不接 CallKit。
nonisolated enum CallUIMode {
    static var usesCallKit: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        !isTestHost
        #endif
    }

    /// 作为单元测试的宿主运行：不读凭据、不连网关、不注册推送。
    static var isTestHost: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #else
        false
        #endif
    }
}
