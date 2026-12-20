#if DEBUG
// 仅 DEBUG 构建：自动化截图验收用的启动参数和深链。Release 里整个文件不参与编译。
// 另外还要过 `DebugLinkGate`：只在模拟器上或带了 `-enableDebugLinks YES` 时生效，真机 Debug 包默认关闭。
//
// 启动参数：
//   -pairLink "simlink://pair?u=…&c=…"   未配对时自动配对
// 深链（xcrun simctl openurl "<模拟器>" "<url>"）：
//   simlink://debug/tab/<messages|calls|settings>
//   simlink://debug/thread?peer=<peer>
//   simlink://debug/compose[?peer=<peer>]
//   simlink://debug/keypad[?number=<n>]
//   simlink://debug/dial?number=<n>                 直接发起去电
//   simlink://debug/call/<answer|decline|hangup|minimize|expand>
//   simlink://debug/layout?mode=<split|compact|auto>   强制两栏 / 单栏（模拟 Duo 展开、折叠）
//   simlink://debug/unpair
// 功能模块自己的深链写在 Features/*/…DebugRoutes.swift 里，这里没认出的路径会转给它们。

import Foundation
import SimlinkCalls
import SimlinkCore
import SimlinkStore
import os

/// 一条调试深链，拆好的路径和参数。
struct DebugRoute {
    /// `simlink://debug/call/answer` → `["call", "answer"]`
    let path: [String]
    let query: [String: String]
    let app: AppModel

    var navigation: AppNavigation { app.navigation }
    var session: Session? { app.session }

    subscript(_ name: String) -> String? { query[name] }

    /// 号码参数，按手输号码规范化。
    func peer(_ name: String = "peer") -> PeerID? {
        query[name].map(PeerInput.normalize)
    }
}

extension AppModel {
    /// 启动参数 `-pairLink <链接>`：未配对时直接配对，省去手动确认。
    func runDebugLaunchActions() async {
        guard case .unpaired = state, let raw = UserDefaults.standard.string(forKey: "pairLink"), !raw.isEmpty else { return }
        AppLog.debug.info("使用 -pairLink 自动配对")
        guard preparePairing(from: raw), let link = pendingPairLink else {
            AppLog.debug.error("-pairLink 解析失败")
            return
        }
        await pair(link: link)
    }

    /// 处理 `simlink://debug/…`。返回 false 表示不是调试链接。
    func handleDebugURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == PairingLink.scheme, url.host()?.lowercased() == "debug" else { return false }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            if let value = item.value { query[item.name] = value }
        }
        let route = DebugRoute(
            path: url.pathComponents.filter { $0 != "/" }.map { $0.lowercased() },
            query: query,
            app: self
        )
        AppLog.debug.info("调试深链 /\(route.path.joined(separator: "/"), privacy: .public)")
        if !handleShellDebugRoute(route), !MessagesDebugRoutes.handle(route), !CallsDebugRoutes.handle(route) {
            AppLog.debug.error("未知的调试深链")
        }
        return true
    }

    private func handleShellDebugRoute(_ route: DebugRoute) -> Bool {
        let navigation = route.navigation
        switch route.path.first {
        case "tab":
            guard let name = route.path.dropFirst().first, let tab = AppTab(rawValue: name) else { return false }
            navigation.selectedTab = tab
        case "thread":
            guard let peer = route.peer() else { return false }
            navigation.openThread(peer)
        case "compose":
            navigation.compose(to: route.peer())
        case "keypad":
            navigation.showKeypad(prefill: route["number"])
        case "dial":
            // 走统一入口：被拦下时的说明（含紧急号码的"用系统电话拨打"）和真实点按一致。
            guard let number = route["number"], let session = route.session else { return false }
            navigation.placeCall(to: number, in: session)
        case "call":
            guard let calls = route.session?.calls else { return false }
            switch route.path.dropFirst().first {
            case "answer": calls.answer()
            case "decline": calls.decline()
            case "hangup": calls.hangUp()
            case "minimize": navigation.isCallMinimized = true
            case "expand": navigation.isCallMinimized = false
            default: return false
            }
        case "layout":
            // mode=split|compact|auto：强制两栏 / 单栏，模拟 Duo 展开、折叠。
            switch route["mode"] {
            case "split": DebugLayout.shared.forcedSplit = true
            case "compact": DebugLayout.shared.forcedSplit = false
            default: DebugLayout.shared.forcedSplit = nil
            }
        case "unpair":
            Task { await unpair() }
        default:
            return false
        }
        return true
    }
}
#endif
