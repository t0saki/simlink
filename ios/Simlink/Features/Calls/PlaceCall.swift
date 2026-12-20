import Foundation
import SimlinkCalls
import SimlinkCore
import os

/// 去电前置检查给用户的说明。能放行的给"仍然呼叫"，由用户决定；硬拦的只有"好"。标题和正文按界面语言取。
struct CallStartIssue: Identifiable, Equatable {
    let id = UUID()
    let error: CallStartError
    /// 用户想拨的号码（原样），坚持拨打时再走一次 `placeCall`。
    let number: String
    /// 这次之前用户已经放行的检查。
    let overrides: CallStartOverrides
    /// 从拨号盘发起：最终拨出后要清空并关掉拨号盘。
    let fromKeypad: Bool

    var title: String { title(in: .current) }

    func title(in language: AppLanguage) -> String {
        switch error {
        case .emergencyNumber: localized("紧急号码", in: language)
        case .likelyNotCallable: localized("可能打不通", in: language)
        case .modemOffline: localized("模块不在线", in: language)
        case .volteUnavailable: localized("VoLTE 未注册", in: language)
        case .noDialableNumber: localized("无法呼叫", in: language)
        case .busy: localized("正在通话中", in: language)
        }
    }

    var message: String { message(in: .current) }

    func message(in language: AppLanguage) -> String {
        switch error {
        case .emergencyNumber(.domestic):
            localized("这通电话会从家里的模块拨出，接到家所在城市的紧急服务。跨境线路可能不稳，人在国内时建议直接用系统电话。", in: language)
        case .emergencyNumber(.foreign):
            localized("这张卡在国内，经网关拨这个号码多半打不通，或接到国内的服务。在当地求助请用系统电话。", in: language)
        case .likelyNotCallable:
            localized("这看起来是短信通道号，通常打不通。", in: language)
        case .modemOffline:
            localized("最近一次状态显示家里的模块不在线，这通电话多半打不出去。", in: language)
        case .volteUnavailable:
            localized("最近一次状态显示模块还没注册上 VoLTE，这通电话可能打不出去。", in: language)
        case .noDialableNumber:
            localized("这个发件人没有可拨的号码（字母发件人或隐藏号码）。", in: language)
        case .busy:
            localized("家里的模块同一时刻只能打一通电话，请先结束当前通话。", in: language)
        }
    }

    /// 紧急号码交给系统电话拨打的链接。只带裸号码：`tel:+86120` 在海外既拨不到急救中心，系统也不会按紧急呼叫处理。
    var systemDialURL: URL? {
        guard case .emergencyNumber = error, let digits = EmergencyNumbers.canonical(number) else { return nil }
        return URL(string: "tel:\(digits)")
    }

    /// 用户坚持时要带上的放行项；硬拦的为 nil。
    var overridesIfInsisting: CallStartOverrides? {
        error.override.map { overrides.union($0) }
    }
}

extension AppNavigation {
    /// 发起去电的唯一入口：信息页的"呼叫"、正文里的号码、通话记录、详情、拨号盘、深链都走这里。
    ///
    /// 前置检查不通过时不建立通话，只把说明放进 `callStartIssue`，由通话窗口弹出
    /// （它在所有 sheet 之上，从哪里发起都看得到）；用户坚持时带上放行项再调一次。成功时展开通话界面。
    /// - Returns: 是否已发起。
    @discardableResult
    func placeCall(
        to number: String, in session: Session,
        allowing overrides: CallStartOverrides = [], fromKeypad: Bool = false
    ) -> Bool {
        do throws(CallStartError) {
            try session.startCall(to: number, allowing: overrides)
            isCallMinimized = false
            if fromKeypad {
                keypadNumber = ""
                isKeypadPresented = false
            }
            return true
        } catch {
            AppLog.app.info("去电前置检查：\(String(describing: error), privacy: .public)")
            callStartIssue = CallStartIssue(error: error, number: number, overrides: overrides, fromKeypad: fromKeypad)
            return false
        }
    }

    /// 用户看过说明后坚持拨打。
    func insistOnCall(_ issue: CallStartIssue, in session: Session) {
        guard let overrides = issue.overridesIfInsisting else { return }
        AppLog.app.info("用户坚持呼叫：\(String(describing: issue.error), privacy: .public)")
        placeCall(to: issue.number, in: session, allowing: overrides, fromKeypad: issue.fromKeypad)
    }
}
