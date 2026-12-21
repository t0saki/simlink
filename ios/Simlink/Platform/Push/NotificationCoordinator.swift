import Foundation
import SimlinkCore
import UIKit
import UserNotifications
import os

/// 普通通知（新短信、未接来电）：申请权限、注册远程通知、登记通知上的操作、前台展示、点按和操作的分发。
///
/// 权限被拒只影响这类通知的展示，VoIP 来电走 PushKit + CallKit，不受影响。
@MainActor
final class NotificationCoordinator: NSObject {
    private let center = UNUserNotificationCenter.current()
    private let push: PushCenter
    /// 用户点了系统通知本体或上面的按钮：交给 app 打开对应的会话 / 通话、回复、回拨。
    /// 返回之后系统才收回给这次操作的后台时间，所以要等处理有了结果再返回。
    var onResponse: (@MainActor (NotificationResponseAction) async -> Void)?
    /// 当前会话的事件流是否连着。连着时 app 内能实时看到新短信，前台就不再弹系统通知。
    var isEventStreamConnected: @MainActor () -> Bool = { false }

    private static let log = Logger(subsystem: AppLog.subsystem, category: "notifications")

    init(push: PushCenter) {
        self.push = push
        super.init()
    }

    /// 必须在 didFinishLaunching 返回前设好代理，否则点通知冷启动 app 时收不到那次点按。
    func install() {
        center.delegate = self
        // 类别也要在启动时就登记：后台被叫醒处理通知上的操作时，系统按登记的类别认按钮。
        center.setNotificationCategories(NotificationCategory.registrations())
        refreshPermission()
    }

    /// 配对成功后申请。已经问过的话系统不会再弹。
    func requestPermission() {
        Task { await requestPermissionAndWait() }
    }

    /// 同 `requestPermission`，等用户做完选择（或系统直接答复）才返回。接着还要问别的权限时用它，免得两个弹窗抢着出。
    func requestPermissionAndWait() async {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            Self.log.info("通知权限：\(granted ? "已允许" : "未允许", privacy: .public)")
        } catch {
            Self.log.error("申请通知权限失败：\(String(describing: type(of: error)), privacy: .public)")
        }
        refreshPermission()
    }

    func refreshPermission() {
        Task {
            let status = await center.notificationSettings().authorizationStatus
            push.setNotificationPermission(Self.permission(status))
        }
    }

    func registerForRemoteNotifications() {
        UIApplication.shared.registerForRemoteNotifications()
    }

    func unregisterForRemoteNotifications() {
        UIApplication.shared.unregisterForRemoteNotifications()
    }

    /// 角标跟着本地的未读数走：推送只在来消息时设角标，读掉之后没有推送来降它。
    func setBadgeCount(_ count: Int) {
        let log = Self.log
        center.setBadgeCount(count) { error in
            if error != nil { log.error("设置角标失败") }
        }
        // 全读完了，通知中心里那些也都过时了。
        if count == 0 { center.removeAllDeliveredNotifications() }
    }

    /// 解除配对：角标和已送达的通知都属于旧网关。
    func clearBadgeAndDelivered() {
        setBadgeCount(0)
    }

    /// app 在前台时系统通知怎么展示。
    static func foregroundOptions(
        for kind: RemoteNotificationKind, eventStreamConnected: Bool, isReplyFailure: Bool = false
    ) -> UNNotificationPresentationOptions {
        // app 自己发的"回复没发出去"：app 里没有别的提示（失败的那条只在会话里），照常弹。
        if isReplyFailure { return [.banner, .list, .sound] }
        // 事件流断着（网关 HTTPS 入口不通、正在重连）时 app 内看不到新短信，系统通知是唯一的提示，照常弹。
        guard eventStreamConnected else { return [.banner, .list, .sound, .badge] }
        switch kind {
        // app 内已有新短信横幅。
        case .sms: return []
        // 来电界面已经收掉，留一条在通知中心。
        case .missedCall: return [.list]
        // 推送测试等：照常弹，方便确认推送通了。
        case .other: return [.banner, .list]
        }
    }

    static func permission(_ status: UNAuthorizationStatus) -> PushCenter.NotificationPermission {
        switch status {
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .authorized, .ephemeral: .authorized
        case .provisional: .provisional
        @unknown default: .unknown
        }
    }
}

extension NotificationCoordinator: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let isReplyFailure = LocalNotification.isReplyFailure(notification.request.content.userInfo)
        let kind = RemoteNotificationKind(userInfo: notification.request.content.userInfo)
        return await foregroundOptions(isReplyFailure: isReplyFailure, kind: kind)
    }

    private func foregroundOptions(isReplyFailure: Bool, kind: RemoteNotificationKind) -> UNNotificationPresentationOptions {
        Self.foregroundOptions(for: kind, eventStreamConnected: isEventStreamConnected(), isReplyFailure: isReplyFailure)
    }

    /// 用 async 版：返回时系统才认为处理完（等同于那时调 completionHandler），回复要等发送有了结果。
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        // userInfo 里的 peer、码、类别都是通知服务扩展解密后写的（docs/api.md 5.2）；解密失败时没有，点开只切 tab。
        let action = NotificationResponseAction(response: response)
        await handle(action)
    }

    private func handle(_ action: NotificationResponseAction) async {
        await onResponse?(action)
    }
}
