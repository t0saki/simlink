import Foundation
import SimlinkCore
import Testing
@testable import Simlink

@Suite("签名环境 → push_env")
struct SigningEnvironmentTests {
    /// 仿 embedded.mobileprovision：CMS 二进制包着一段明文 plist。
    private func profile(entitlements: String?) -> Data {
        let body = entitlements.map { "<key>Entitlements</key><dict>\($0)</dict>" } ?? ""
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict><key>Name</key><string>test</string>\(body)</dict></plist>
            """
        var data = Data([0x30, 0x82, 0x4e, 0x1d, 0x06, 0x09, 0x00, 0xff])
        data.append(Data(plist.utf8))
        data.append(Data([0xa0, 0x82, 0x0b, 0x00, 0x3c, 0x2f]))
        return data
    }

    @Test("按描述文件里的 aps-environment：development → sandbox，production → production")
    func fromProfile() {
        let dev = profile(entitlements: "<key>aps-environment</key><string>development</string>")
        let prod = profile(entitlements: "<key>aps-environment</key><string>production</string>")
        #expect(SigningEnvironment.pushEnvironment(provisioningProfile: dev) == .sandbox)
        #expect(SigningEnvironment.pushEnvironment(provisioningProfile: prod) == .production)
    }

    @Test("包里没有描述文件（App Store、TestFlight）：生产环境")
    func noProfile() {
        #expect(SigningEnvironment.pushEnvironment(provisioningProfile: nil) == .production)
    }

    @Test("认不出：不上报 push_env")
    func unrecognized() {
        #expect(SigningEnvironment.pushEnvironment(provisioningProfile: profile(entitlements: nil)) == nil)
        #expect(SigningEnvironment.pushEnvironment(provisioningProfile: profile(entitlements: "")) == nil)
        #expect(SigningEnvironment.pushEnvironment(provisioningProfile: Data([0x00, 0x01, 0x02])) == nil)
        #expect(SigningEnvironment.pushEnvironment(provisioningProfile: Data("<?xml broken".utf8)) == nil)
    }
}
