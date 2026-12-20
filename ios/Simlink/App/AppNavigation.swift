import Observation
import SimlinkCalls
import SimlinkCore

/// 主界面的三个 tab。
enum AppTab: String, Hashable, CaseIterable, Sendable {
    case messages
    case calls
    case settings
}

/// 全 app 的导航状态：选中的 tab、各 tab 里选中的项、弹出的页面。
///
/// Duo 折叠/展开、iPad 分屏时视图会被重建，所以选中状态只存这里，视图里不要用 `@State` 存。
@MainActor
@Observable
final class AppNavigation {
    var selectedTab: AppTab = .messages

    // MARK: 信息

    /// 信息 tab 当前打开的会话。compact 下非 nil 即显示对话页，regular 下是右栏内容。
    var selectedThread: PeerID?
    /// 是否正在写新信息。
    var isComposing = false
    /// 写新信息时预填的收件人（从通话记录"发信息"跳过来时）。
    var composeRecipient: PeerID?
    /// 打开会话后要滚到并短暂高亮的消息（从搜索结果进来时）。对话页用完即清。
    var focusedMessageID: String?

    // MARK: 电话

    /// 电话 tab 当前选中的通话记录（`CallRecord.id`）。
    var selectedCallID: String?
    /// 是否显示拨号盘。
    var isKeypadPresented = false
    /// 拨号盘上已输入的号码。放这里是为了折叠/展开时不丢。
    var keypadNumber = ""
    /// 最近通话只看未接来电。
    var showsMissedCallsOnly = false
    /// 发起去电被前置检查拦下时要弹的说明（见 `placeCall(to:in:)`）。由通话界面的窗口负责显示。
    var callStartIssue: CallStartIssue?

    // MARK: 通话界面

    /// 进行中的通话界面是否被收起成"返回通话"条。由 Calls 功能读写。
    var isCallMinimized = false
    /// 通话界面里的按键音键盘是否展开。换一通电话时由 Calls 功能重置。
    var isInCallKeypadShown = false

    // MARK: - 跨功能跳转

    /// 打开某个会话（从横幅、通话记录、深链跳过来）。`messageID` 非 nil 时滚到那条并短暂高亮。
    func openThread(_ peer: PeerID, focusing messageID: String? = nil) {
        selectedTab = .messages
        isComposing = false
        // 拨号盘是电话 tab 上的 sheet，不收起的话会盖住刚打开的对话。
        isKeypadPresented = false
        focusedMessageID = messageID
        selectedThread = peer
    }

    /// 写新信息，可预填收件人。
    func compose(to peer: PeerID? = nil) {
        selectedTab = .messages
        composeRecipient = peer
        isComposing = true
    }

    /// 打开拨号盘，可预填号码（会覆盖已输入的号码）。
    func showKeypad(prefill: String? = nil) {
        selectedTab = .calls
        if let prefill { keypadNumber = prefill }
        isKeypadPresented = true
    }

    /// 选中一条通话记录。
    func openCall(_ id: String) {
        selectedTab = .calls
        isKeypadPresented = false
        selectedCallID = id
    }

    func showSettings() {
        selectedTab = .settings
    }

    /// 解除配对后回到初始状态。
    func reset() {
        selectedTab = .messages
        selectedThread = nil
        isComposing = false
        composeRecipient = nil
        focusedMessageID = nil
        selectedCallID = nil
        isKeypadPresented = false
        keypadNumber = ""
        isCallMinimized = false
        showsMissedCallsOnly = false
        callStartIssue = nil
        isInCallKeypadShown = false
    }
}

extension AppNavigation {
    /// 全屏通话界面正盖在主界面上（收起成顶部条时不算）。被盖住的对话页不能算"看到了"。
    func isCallCoveringScreen(in session: Session) -> Bool {
        guard let call = session.calls.current else { return false }
        return !isCallMinimized && InAppCallScreenPolicy.showsScreen(for: call)
    }
}
