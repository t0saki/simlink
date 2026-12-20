#if DEBUG
import SimlinkCalls
import SimlinkCore
import SimlinkStore
import os

/// 电话功能自己的调试深链（`simlink://debug/<…>`）。壳层和信息都没认出的路径会转到这里。
/// 返回 true 表示已处理。
///
///   simlink://debug/calls/dial?number=<n>        走统一入口发起去电（紧急号码等会弹说明）
///   simlink://debug/calls/select?index=<n>       选中当前列表（含筛选）里第 n 条记录，或 ?id=<callID>
///   simlink://debug/calls/deselect
///   simlink://debug/calls/closekeypad            收起 compact 下的拨号盘 sheet
///   simlink://debug/calls/filter?missed=<0|1>
///   simlink://debug/calls/dismiss                关掉去电前的提示（相当于"取消"/"好"）
///   simlink://debug/calls/insist                 对当前去电提示选"仍然呼叫"/"经网关拨打"（simctl 点不了 alert 按钮）
///   simlink://debug/call/dtmf?digits=<0-9*#>     通话中按键（同时展开按键音键盘）
///   simlink://debug/call/mute?on=<0|1>
///   simlink://debug/call/speaker?on=<0|1>
///   simlink://debug/call/keypad?show=<0|1>       通话界面里的按键音键盘
///   simlink://debug/call/record?on=<0|1>         通话中开始 / 暂停录音（模拟器上先 `simctl privacy … grant microphone`）
enum CallsDebugRoutes {
    static func handle(_ route: DebugRoute) -> Bool {
        let navigation = route.navigation
        switch (route.path.first, route.path.dropFirst().first) {
        case ("calls", "dial"):
            guard let number = route["number"], let session = route.session else { return false }
            navigation.placeCall(to: number, in: session)
        case ("calls", "select"):
            guard let session = route.session else { return false }
            navigation.selectedTab = .calls
            if let id = route["id"] {
                navigation.openCall(id)
            } else {
                let index = Int(route["index"] ?? "0") ?? 0
                let missedOnly = navigation.showsMissedCallsOnly
                Task {
                    let all = (try? await session.database.calls()) ?? []
                    let visible = missedOnly ? all.filter(\.isMissed) : all
                    guard visible.indices.contains(index) else { return }
                    navigation.openCall(visible[index].id)
                }
            }
        case ("calls", "closekeypad"):
            navigation.isKeypadPresented = false
        case ("calls", "deselect"):
            navigation.selectedCallID = nil
        case ("calls", "filter"):
            navigation.selectedTab = .calls
            navigation.showsMissedCallsOnly = route["missed"] == "1"
        case ("calls", "dismiss"):
            navigation.callStartIssue = nil
        case ("calls", "insist"):
            guard let issue = navigation.callStartIssue, let session = route.session else { return false }
            navigation.callStartIssue = nil
            // 按钮点击时是 SwiftUI 自己收起 alert；这里是代码清空，要等一次渲染把旧 alert 收掉，下一项提示才弹得出来。
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(600))
                navigation.insistOnCall(issue, in: session)
            }
        case ("call", "dtmf"):
            guard let calls = route.session?.calls, let digits = route["digits"] else { return false }
            navigation.isInCallKeypadShown = true
            for digit in digits { calls.sendDTMF(String(digit)) }
        case ("call", "mute"):
            guard let calls = route.session?.calls else { return false }
            calls.setMuted(route["on"] != "0")
        case ("call", "speaker"):
            guard let calls = route.session?.calls else { return false }
            calls.setSpeaker(route["on"] != "0")
        case ("call", "keypad"):
            navigation.isInCallKeypadShown = route["show"] != "0"
        case ("call", "record"):
            guard let session = route.session, let call = session.calls.current, call.phase == .active else { return false }
            if route["on"] == "0" {
                session.recorder.pause()
            } else {
                let recorder = session.recorder
                Task {
                    if let failure = await recorder.start(callID: call.id) {
                        AppLog.debug.error("调试深链开始录音失败：\(String(describing: failure), privacy: .public)")
                    }
                }
            }
        default:
            return false
        }
        return true
    }
}
#endif
