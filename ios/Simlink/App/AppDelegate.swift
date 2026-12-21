import Foundation
import Intents
import SimlinkCalls
import SimlinkCore
import UIKit
import os

/// 进程级的启动：读凭据、建会话、接 PushKit / CallKit / 通知。都在 didFinishLaunching 里完成，
/// 不依赖任何界面出现——VoIP 推送可能在后台冷启动 app。
final class AppDelegate: NSObject, UIApplicationDelegate {
    let app = AppModel()
    let push = PushCenter.fromBundle(isSupported: CallUIMode.usesCallKit)

    /// 真机上全进程共用的 CallKit 适配器；模拟器上为 nil，用 app 内界面。
    private(set) var callKit: CallKitCallUI?
    private var voip: VoIPPushRegistrar?
    private var notifications: NotificationCoordinator?
    private var replier: NotificationReplier?
    private var observers: [any NSObjectProtocol] = []
    /// 正在弹权限请求（通知、麦克风）。弹窗收起时 app 会重新变成活跃，那时不再叠着问。
    private var isRequestingPermissions = false

    private static let log = Logger(subsystem: AppLog.subsystem, category: "launch")

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        guard !CallUIMode.isTestHost else { return true }

        let notifications = NotificationCoordinator(push: push)
        notifications.onResponse = { [weak self] action in await self?.handleNotificationResponse(action) }
        replier = NotificationReplier(
            target: { [weak self] in self?.replyTarget ?? .notPaired }, poster: SystemNotificationPoster())
        notifications.isEventStreamConnected = { [weak self] in self?.app.session?.connectionState == .connected }
        push.onRequestNotificationPermission = { [weak notifications] in notifications?.requestPermission() }
        notifications.install()
        self.notifications = notifications

        if CallUIMode.usesCallKit {
            let callKit = CallKitCallUI.live()
            self.callKit = callKit
            app.makeSystemCallUI = { callKit }
            voip = makeVoIPRegistrar(callKit: callKit)
        }
        app.onSessionChange = { [weak self] change in self?.sessionChanged(change) }

        // 先读凭据建会话，再打开 PushKit：推送一到，CallManager 已经在了。
        // 已配对、未配对经 onSessionChange 开关 VoIP 注册。
        app.loadCredentialsIfNeeded()
        if case .credentialsUnavailable = app.state {
            // 重启后没解锁过：不知道有没有配对，先照常收推送（来了也只能按未接报告）。
            // 解锁后重读，确认未配对时经 onSessionChange(.notPaired) 关掉。
            voip?.setEnabled(true)
        }
        if let token = voip?.cachedToken { push.updateVoIPToken(token) }

        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.notifications?.refreshPermission()
                self?.push.retryIfNeeded()
                self?.requestMicrophoneIfNeeded()
            }
        })
        Self.log.info("启动完成：\(CallUIMode.usesCallKit ? "CallKit" : "app 内来电界面", privacy: .public)")
        return true
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        app.retryLoadingCredentials()
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        push.updateAPNsToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        Self.log.error("注册远程通知失败：\((error as NSError).code, privacy: .public)")
    }

    // MARK: - 内部

    private func makeVoIPRegistrar(callKit: CallKitCallUI) -> VoIPPushRegistrar {
        let app = app
        let coordinator = VoIPPushCoordinator(reporter: callKit) {
            switch app.voipPushReadiness {
            case .ready: app.session.map { .ready($0.calls) } ?? .notPaired
            case .notPaired: .notPaired
            case .unavailable: .unavailable
            }
        }
        coordinator.onHandOff = { _ in app.session?.prepareForIncomingCall() }
        let registrar = VoIPPushRegistrar(coordinator: coordinator) { [weak self] token in
            self?.push.updateVoIPToken(token)
        }
        registrar.onPushHandled = { app.session?.incomingPushHandled() }
        return registrar
    }

    private func sessionChanged(_ change: AppModel.SessionChange) {
        switch change {
        case .restored(let session), .paired(let session):
            let client = session.client
            push.attach { try await client.updateDevice($0) }
            session.onBadgeCountChange = { [weak notifications] in notifications?.setBadgeCount($0) }
            voip?.setEnabled(true)
            notifications?.registerForRemoteNotifications()
            if case .paired = change { requestPermissionsAfterPairing(session) }
        case .ended:
            push.detach()
            voip?.setEnabled(false)
            notifications?.unregisterForRemoteNotifications()
            notifications?.clearBadgeAndDelivered()
        case .notPaired:
            voip?.setEnabled(false)
        }
    }

    /// 刚配对成功：先问通知，再问麦克风（系统的权限弹窗一次只能显示一个）。
    ///
    /// 麦克风要在第一通电话之前问好：锁屏接听时弹不出权限请求，没有权限的话对方听不到声音。
    private func requestPermissionsAfterPairing(_ session: Session) {
        guard !Self.skipsPermissionPrompts else { return }
        isRequestingPermissions = true
        let microphone = session.microphone
        let notifications = notifications
        Task {
            await notifications?.requestPermissionAndWait()
            if microphone.status == .undetermined { _ = await microphone.request() }
            isRequestingPermissions = false
        }
    }

    /// 回到前台时补问麦克风：配对时没问成的，或者在这个版本之前就配对了的。问过的不再弹（系统也不会再弹）。
    private func requestMicrophoneIfNeeded() {
        guard !Self.skipsPermissionPrompts, !isRequestingPermissions,
              let microphone = app.session?.microphone, microphone.status == .undetermined else { return }
        isRequestingPermissions = true
        Task {
            _ = await microphone.request()
            isRequestingPermissions = false
        }
    }

    private func handleNotificationResponse(_ action: NotificationResponseAction) async {
        switch action {
        case .open(let destination):
            openNotification(destination)
        case .reply(let request):
            await replier?.reply(request)
        case .callBack(let peer):
            // 和从系统"最近通话"回拨同一个入口：未配对时提示，前置检查照样只提示、可坚持。
            app.navigation.selectedTab = .calls
            app.handleStartCall(number: peer)
        case .none:
            break
        }
    }

    /// 收到通知上的回复时，有没有能用的会话。解除配对进行中按未配对处理（同 VoIP 推送）。
    private var replyTarget: NotificationReplier.Target {
        switch app.voipPushReadiness {
        case .ready: app.session.map { .session($0) } ?? .notPaired
        case .notPaired: .notPaired
        case .unavailable: .unavailable
        }
    }

    private func openNotification(_ destination: NotificationDestination) {
        guard app.isPaired else { return }
        switch destination {
        case .thread(let peer):
            // 和点 app 内横幅一样：先收起"选择文本"，再打开会话。会话还没同步到本地时先是空的，同步完就出现。
            MessagesUIState.shared.selectingText = nil
            app.navigation.openThread(peer)
        case .call(let id):
            app.navigation.openCall(id)
        case .tab(.missedCall):
            app.navigation.selectedTab = .calls
        case .tab:
            app.navigation.selectedTab = .messages
        }
    }

    /// 界面测试里系统权限弹窗会挡住点按，用启动参数 `-skipNotificationPrompt YES` 跳过通知和麦克风的权限请求（仅 DEBUG）。
    private static var skipsPermissionPrompts: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "skipNotificationPrompt")
        #else
        false
        #endif
    }
}

/// 从系统"最近通话"、通讯录、Siri 回拨时送来的 NSUserActivity。
nonisolated enum StartCallActivity {
    /// 能处理的 activity 类型。`INStartAudioCallIntent` 是旧系统留下的写法，一并接住。
    static let activityTypes = ["INStartCallIntent", "INStartAudioCallIntent"]

    /// 取要拨的号码；取不到为 nil。
    static func number(from activity: NSUserActivity) -> String? {
        let intent = activity.interaction?.intent
        let contacts = (intent as? INStartCallIntent)?.contacts
        guard let value = contacts?.first?.personHandle?.value?.trimmingCharacters(in: .whitespaces),
              !value.isEmpty else { return nil }
        return value
    }
}
