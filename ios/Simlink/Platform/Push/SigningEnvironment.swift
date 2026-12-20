import Foundation
import SimlinkCore

/// 这个包实际签名用的 APNs 环境，决定上报的 `push_env`（docs/api.md 2.3）。
///
/// 不能用构建配置推断：Xcode 签名时会按描述文件改写 entitlements 里的 `aps-environment`
/// （Release 配置用开发描述文件装到手机，签名里仍是 development），token 也就属于 sandbox。
/// 所以运行时读包里的 embedded.mobileprovision。
nonisolated enum SigningEnvironment {
    static func current(bundle: Bundle = .main) -> DeviceInfo.PushEnvironment? {
        #if targetEnvironment(simulator)
        // 模拟器拿到的 token 属于 sandbox。
        return .sandbox
        #else
        let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision")
        return pushEnvironment(provisioningProfile: url.flatMap { try? Data(contentsOf: $0) })
        #endif
    }

    /// - Parameter data: embedded.mobileprovision 的内容；nil 表示包里没有。
    ///   App Store、TestFlight 的包里没有它，用的是生产环境。
    /// - Returns: 认不出时为 nil，不上报这个字段（服务端按 sandbox 处理）。
    static func pushEnvironment(provisioningProfile data: Data?) -> DeviceInfo.PushEnvironment? {
        guard let data else { return .production }
        guard let raw = entitlements(provisioningProfile: data)?["aps-environment"] as? String else { return nil }
        return DeviceInfo.PushEnvironment(apsEnvironment: raw)
    }

    /// 描述文件是 CMS 签名包着的明文 plist，直接截出 plist 那段解析，不验签（只用来选推送环境）。
    private static func entitlements(provisioningProfile data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return nil }
        let plist = data.subdata(in: start.lowerBound..<end.upperBound)
        let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        return root?["Entitlements"] as? [String: Any]
    }
}
