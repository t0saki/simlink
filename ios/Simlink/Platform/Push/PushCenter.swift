import Foundation
import Observation
import SimlinkCore
import os

/// 推送相关的状态：两种 token、通知权限，以及把 token 上报给网关（`PUT /v1/device`）。
///
/// token 可能比会话先到（冷启动时），也可能在会话期间变化，所以这里记住最新值，
/// 有会话时把还没报过的字段报上去。日志里只记有无和长度，不记 token 本身。
///
/// 报过的也要隔一阵重报：APNs 说 token 作废时网关会把它删掉、等 app 再报（docs/api.md 5.0），
/// 而 app 可以在后台活很多天不重启。不重报的话来电就一直不响，用户还不知道。
@MainActor
@Observable
final class PushCenter {
    enum NotificationPermission: Equatable {
        /// 还没读到。
        case unknown
        case notDetermined
        case denied
        case authorized
        /// 临时授权（通知静默进通知中心）。
        case provisional
    }

    enum VoIPRegistration: Equatable {
        /// 这台设备上用不了（模拟器）。
        case unsupported
        /// 没配对，不需要。
        case inactive
        /// 在等系统给 token。
        case waitingForToken
        case reporting
        /// 网关已经收到 token。
        case registered
        /// 上报失败，附可读原因；回到前台时重试。
        case failed(String)
    }

    /// 把设备信息发给当前会话的网关。测试里换成假的。
    typealias Reporter = @MainActor (DeviceInfo) async throws -> Void

    private(set) var notificationPermission: NotificationPermission = .unknown
    private(set) var voipRegistration: VoIPRegistration

    @ObservationIgnored private let environment: DeviceInfo.PushEnvironment?
    @ObservationIgnored private let bundleID: String?
    @ObservationIgnored private let isSupported: Bool
    @ObservationIgnored private var voipToken: String?
    @ObservationIgnored private var apnsToken: String?
    @ObservationIgnored private var reporter: Reporter?
    /// 当前会话的网关已经收到的值。换会话时清空。
    @ObservationIgnored private var reportedVoIPToken: String?
    @ObservationIgnored private var reportedAPNsToken: String?
    @ObservationIgnored private var reportTask: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherReport = false
    /// 最近一次上报成功的时间。换会话时清空。
    @ObservationIgnored private var lastReportAt: Date?
    @ObservationIgnored private let refreshInterval: TimeInterval
    @ObservationIgnored private let now: () -> Date
    /// 设置页点"允许通知"时调用，由 `AppDelegate` 接到 `NotificationCoordinator`。
    @ObservationIgnored var onRequestNotificationPermission: (@MainActor () -> Void)?

    private static let log = Logger(subsystem: AppLog.subsystem, category: "push")

    /// - Parameters:
    ///   - environment: 签名里 `aps-environment` 对应的 `push_env`；nil 时不上报这个字段。
    ///   - isSupported: PushKit 能不能用（模拟器上不能）。
    ///   - refreshInterval: 回到前台时，距上次成功上报超过这么久就把 token 全部重报一遍。
    init(
        environment: DeviceInfo.PushEnvironment?, bundleID: String?, isSupported: Bool,
        refreshInterval: TimeInterval = 600, now: @escaping () -> Date = { Date() }
    ) {
        self.environment = environment
        self.bundleID = bundleID
        self.isSupported = isSupported
        self.refreshInterval = refreshInterval
        self.now = now
        voipRegistration = isSupported ? .inactive : .unsupported
    }

    /// 环境按包里实际签名用的描述文件定（见 `SigningEnvironment`）。
    static func fromBundle(isSupported: Bool) -> PushCenter {
        PushCenter(
            environment: SigningEnvironment.current(),
            bundleID: Bundle.main.bundleIdentifier,
            isSupported: isSupported)
    }

    // MARK: - 会话

    /// 有了会话（启动时恢复或刚配对）：之后的 token 都报给它。
    func attach(reporter: @escaping Reporter) {
        reportTask?.cancel()
        reportTask = nil
        self.reporter = reporter
        reportedVoIPToken = nil
        reportedAPNsToken = nil
        lastReportAt = nil
        refreshVoIPState(clearingFailure: true)
        reportIfNeeded()
    }

    /// 会话没了（解除配对）：网关那边 `DELETE /v1/device` 已经删掉了这台设备的 token。
    func detach() {
        reportTask?.cancel()
        reportTask = nil
        reporter = nil
        reportedVoIPToken = nil
        reportedAPNsToken = nil
        lastReportAt = nil
        needsAnotherReport = false
        refreshVoIPState(clearingFailure: true)
    }

    // MARK: - token

    func updateVoIPToken(_ token: Data?) {
        let hex = token.map(DeviceInfo.hexToken)
        Self.log.info("VoIP token \(hex == nil ? "失效" : "已更新（\(token?.count ?? 0) 字节）", privacy: .public)")
        guard hex != voipToken else { return }
        voipToken = hex
        refreshVoIPState()
        reportIfNeeded()
    }

    func updateAPNsToken(_ token: Data?) {
        let hex = token.map(DeviceInfo.hexToken)
        Self.log.info("APNs token \(hex == nil ? "失效" : "已更新（\(token?.count ?? 0) 字节）", privacy: .public)")
        guard hex != apnsToken else { return }
        apnsToken = hex
        reportIfNeeded()
    }

    /// 回到前台：上次失败的话再报一次；太久没报过就全部重报一遍。
    func retryIfNeeded() {
        reportIfNeeded()
    }

    func requestNotificationPermission() {
        onRequestNotificationPermission?()
    }

    func setNotificationPermission(_ permission: NotificationPermission) {
        if permission != notificationPermission { notificationPermission = permission }
    }

    // MARK: - 上报

    private var hasUnreported: Bool {
        (voipToken != nil && voipToken != reportedVoIPToken) || (apnsToken != nil && apnsToken != reportedAPNsToken)
    }

    /// 该把已经报过的 token 再报一遍了。
    private var isRefreshDue: Bool {
        guard let lastReportAt, voipToken != nil || apnsToken != nil else { return false }
        return now().timeIntervalSince(lastReportAt) >= refreshInterval
    }

    private func reportIfNeeded() {
        guard reporter != nil, hasUnreported || isRefreshDue else { return }
        guard reportTask == nil else {
            needsAnotherReport = true
            return
        }
        reportTask = Task { await self.runReports() }
    }

    private func runReports() async {
        repeat {
            needsAnotherReport = false
            let refreshing = isRefreshDue
            guard let reporter, hasUnreported || refreshing else { break }
            let voip = refreshing || voipToken != reportedVoIPToken ? voipToken : nil
            let apns = refreshing || apnsToken != reportedAPNsToken ? apnsToken : nil
            // 平时只带变了的字段：服务端按字段合并，没带的保持原值（docs/api.md 2.3）。重报时全带上。
            let info = DeviceInfo(apnsToken: apns, voipToken: voip, pushEnvironment: environment, bundleID: bundleID)
            // 重报已经报过的 token 不动界面状态：网关多半还留着它，这次不成也不算"没注册上"。
            if voipToken != reportedVoIPToken { setVoIP(.reporting) }
            do {
                try await reporter(info)
                guard !Task.isCancelled else { return }
                if let voip { reportedVoIPToken = voip }
                if let apns { reportedAPNsToken = apns }
                lastReportAt = now()
                Self.log.info("推送 token 已上报（voip：\(voip != nil, privacy: .public)，apns：\(apns != nil, privacy: .public)）")
                refreshVoIPState()
            } catch {
                guard !Task.isCancelled else { return }
                Self.log.error("推送 token 上报失败：\(ErrorText.describe(error), privacy: .public)")
                if voipToken != reportedVoIPToken {
                    setVoIP(.failed(ErrorText.describe(error)))
                }
                break
            }
        } while needsAnotherReport
        reportTask = nil
    }

    private func refreshVoIPState(clearingFailure: Bool = false) {
        if clearingFailure, case .failed = voipRegistration { voipRegistration = .inactive }
        guard isSupported else { return setVoIP(.unsupported) }
        guard reporter != nil else { return setVoIP(.inactive) }
        guard let voipToken else { return setVoIP(.waitingForToken) }
        if voipToken == reportedVoIPToken {
            setVoIP(.registered)
        } else if case .failed = voipRegistration {
            // 等重试，保留失败原因。
        } else {
            setVoIP(.reporting)
        }
    }

    private func setVoIP(_ state: VoIPRegistration) {
        if state != voipRegistration { voipRegistration = state }
    }
}
