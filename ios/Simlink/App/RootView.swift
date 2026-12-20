import SwiftUI
import UIKit

/// 根视图：按配对状态切换配对引导和主界面，接住深链和前后台变化。
struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var app = app
        Group {
            switch app.state {
            case .launching:
                Color(.systemBackground).ignoresSafeArea()
            case .credentialsUnavailable:
                ContentUnavailableView {
                    Label("暂时读不到配对信息", systemImage: "lock")
                } description: {
                    Text("iPhone 解锁后会自动重试。配对信息还在，不需要重新配对。")
                } actions: {
                    Button("重试") { app.retryLoadingCredentials() }
                }
            case .unpaired:
                PairingFlowView()
            case .paired(let session):
                MainTabView()
                    .environment(session)
                    // 同一个 Session 期间保持视图身份；换一次配对就是全新的界面。
                    .id(ObjectIdentifier(session))
            }
        }
        .task { await app.start() }
        .onOpenURL { app.handleOpenURL($0) }
        .onContinueUserActivity(StartCallActivity.activityTypes[0], perform: continueStartCall)
        .onContinueUserActivity(StartCallActivity.activityTypes[1], perform: continueStartCall)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            app.retryLoadingCredentials()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            app.scenePhaseChanged(phase)
        }
        .alert(
            app.notice?.title ?? "",
            isPresented: Binding(get: { app.notice != nil }, set: { if !$0 { app.notice = nil } }),
            presenting: app.notice
        ) { _ in
            Button("好") {}
        } message: { notice in
            Text(notice.message)
        }
    }

    private func continueStartCall(_ activity: NSUserActivity) {
        guard let number = StartCallActivity.number(from: activity) else {
            app.notice = AppModel.Notice(title: localized("无法呼叫"), message: localized("没有拿到要拨打的号码。"))
            return
        }
        app.handleStartCall(number: number)
    }
}

/// 已配对后的主界面：信息 / 电话 / 设置。
struct MainTabView: View {
    @Environment(AppNavigation.self) private var navigation
    @Environment(Session.self) private var session

    var body: some View {
        @Bindable var navigation = navigation
        TabView(selection: $navigation.selectedTab) {
            Tab("信息", systemImage: "message", value: AppTab.messages) {
                MessagesRootView()
            }
            .badge(session.unreadMessageCount)

            Tab("电话", systemImage: "phone", value: AppTab.calls) {
                CallsRootView()
            }
            .badge(session.unseenMissedCallCount)

            Tab("设置", systemImage: "gearshape", value: AppTab.settings) {
                NavigationStack {
                    SettingsView()
                }
            }
        }
        .callPresentation()
        .incomingMessageBanner()
    }
}
