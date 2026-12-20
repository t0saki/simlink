import Foundation
import Observation
import SimlinkCalls
import SimlinkCore
import SwiftUI
import UIKit
import os

/// app 的顶层状态：有没有配对、配对流程、前后台。
@MainActor
@Observable
final class AppModel {
    enum State {
        /// 正在读 Keychain。
        case launching
        /// Keychain 暂时读不出来（比如重启后还没解锁）。凭据还在，稍后自动重试。
        case credentialsUnavailable
        case unpaired
        case paired(Session)
    }

    enum PairingPhase: Equatable {
        case idle
        case pairing
        /// 可以用同一个链接重试。
        case failed(String)
        /// 配对码已被网关用掉，同一个链接再试也没用，要重新生成二维码。
        case needsNewCode(String)
    }

    /// 弹一个只有"好"按钮的提示。标题和正文原样显示，构造时就按界面语言取好。
    struct Notice: Identifiable, Equatable {
        let id = UUID()
        var title: String
        var message: String
    }

    /// 会话的变化，推送注册据此开关。
    enum SessionChange {
        /// 启动时读到了已有的配对。
        case restored(Session)
        /// 刚配对成功。
        case paired(Session)
        /// 解除配对或配对失效。
        case ended
        /// 读凭据后确认本来就没有配对（启动时，或重启后首次解锁再读）。
        case notPaired
    }

    /// 用配对链接换凭据。测试里换成假的。
    typealias Pairer = @Sendable (PairingLink, String) async throws -> Credentials
    /// 尽力撤销网关上的一台设备。测试里换成假的。
    typealias Revoker = @Sendable (Credentials) async -> Void

    private(set) var state: State = .launching

    // MARK: 配对流程（放这里而不是视图里：折叠/展开时不丢）

    /// 已解析、等用户确认的配对链接。非 nil 时显示确认页。
    var pendingPairLink: PairingLink?
    /// "粘贴配对链接"输入框的内容。
    var pairingInput = ""
    /// 输入框内容解析失败的原因。
    var pairingInputError: String?
    var isScannerPresented = false
    private(set) var pairingPhase: PairingPhase = .idle
    /// 解除配对进行中（挂断、吊销、清库都要等）。
    private(set) var isUnpairing = false

    var notice: Notice?

    let navigation = AppNavigation()
    let peers = PeerDirectory()

    @ObservationIgnored private let credentialStore: any CredentialStore
    /// 与通知服务扩展共享的推送密钥。没配共享访问组（或在单元测试宿主里）时为 nil。
    @ObservationIgnored private let pushKeyStore: (any PushKeyStore)?
    @ObservationIgnored private let pairer: Pairer
    @ObservationIgnored private let revoker: Revoker
    @ObservationIgnored let debugLinksEnabled: Bool
    @ObservationIgnored private var isForeground = false
    @ObservationIgnored private var didStart = false
    @ObservationIgnored private var didLoadCredentials = false

    /// 新会话用的系统通话界面。真机上由 `AppDelegate` 换成全进程共用的 CallKit 适配器。
    @ObservationIgnored var makeSystemCallUI: @MainActor () -> any SystemCallUI = { InAppCallUI() }
    /// 会话出现或消失时调用（推送注册、通知权限）。
    @ObservationIgnored var onSessionChange: (@MainActor (SessionChange) -> Void)?

    init(
        credentialStore: any CredentialStore = AppModel.makeCredentialStore(),
        pushKeyStore: (any PushKeyStore)? = AppModel.makePushKeyStore(),
        debugLinksEnabled: Bool = DebugLinkGate.isEnabledForThisProcess,
        pairer: @escaping Pairer = { try await Pairing.pair(link: $0, deviceName: $1) },
        revoker: @escaping Revoker = { try? await HTTPGatewayClient(credentials: $0).unpair() }
    ) {
        self.credentialStore = credentialStore
        self.pushKeyStore = pushKeyStore
        self.debugLinksEnabled = debugLinksEnabled
        self.pairer = pairer
        self.revoker = revoker
    }

    nonisolated static func makeCredentialStore() -> KeychainCredentialStore {
        KeychainCredentialStore(service: (Bundle.main.bundleIdentifier ?? "io.github.t0saki.simlink") + ".gateway")
    }

    /// 共享访问组名由构建设置展开进 Info.plist（带 Team ID 前缀）。单元测试宿主不碰真实 Keychain。
    nonisolated static func makePushKeyStore() -> KeychainPushKeyStore? {
        guard !CallUIMode.isTestHost, let group = KeychainPushKeyStore.sharedAccessGroup() else { return nil }
        return KeychainPushKeyStore(accessGroup: group)
    }

    var session: Session? {
        if case .paired(let session) = state { session } else { nil }
    }

    var isPaired: Bool { session != nil }

    private var isUnpaired: Bool {
        if case .unpaired = state { true } else { false }
    }

    // MARK: - 启动

    /// 读凭据并建好会话。只执行一次。
    ///
    /// 由 `AppDelegate` 在进程启动时调用，不等界面出现：VoIP 推送可能在后台冷启动 app，那时没有任何界面。
    func loadCredentialsIfNeeded() {
        guard !didLoadCredentials else { return }
        didLoadCredentials = true
        loadCredentials()
    }

    /// 界面出现后调用：确保凭据已读，再跑调试用的启动动作。只执行一次。
    func start() async {
        guard !didStart else { return }
        didStart = true
        loadCredentialsIfNeeded()
        #if DEBUG
        if debugLinksEnabled { await runDebugLaunchActions() }
        #endif
    }

    /// 暂时读不出凭据时，回前台、受保护数据可用、用户点"重试"都会走这里。
    func retryLoadingCredentials() {
        guard case .credentialsUnavailable = state else { return }
        loadCredentials()
    }

    private func loadCredentials() {
        do {
            if let credentials = try credentialStore.load() {
                mirrorPushKey(credentials)
                let session = Session.open(credentials: credentials, systemUI: makeSystemCallUI())
                install(session)
                onSessionChange?(.restored(session))
            } else {
                mirrorPushKey(nil)
                state = .unpaired
                onSessionChange?(.notPaired)
            }
        } catch CredentialStoreError.corruptData {
            AppLog.app.error("凭据已损坏，清掉重新配对")
            try? credentialStore.clear()
            mirrorPushKey(nil)
            state = .unpaired
            onSessionChange?(.notPaired)
        } catch {
            // 锁屏、数据保护等暂时性错误：凭据还在，删了就得让网关重新出二维码，所以只等着重试。
            AppLog.app.error("暂时读不到凭据：\(String(describing: error), privacy: .public)")
            state = .credentialsUnavailable
        }
    }

    private func install(_ session: Session) {
        if let old = self.session, old !== session {
            // 正常流程走不到这里（配对有重入保护）；兜底：被换掉的旧会话不停掉的话，同步和事件流还会继续写库。
            Task { await old.shutdown() }
        }
        session.onUnauthorized = { [weak self, weak session] in
            guard let self, let session else { return }
            Task { await self.handleUnauthorized(session) }
        }
        state = .paired(session)
        if isForeground { session.enterForeground() }
        session.reportDevice()
    }

    /// 把当前凭据里的 `push_key` 写进和通知服务扩展共享的 Keychain 条目；没有配对时删掉。
    ///
    /// 每次有会话（启动恢复、刚配对）都写一遍，幂等：通知扩展上线前就已配对的设备，升级后第一次启动自动补上，
    /// 不用重新配对。写失败只影响通知能不能显示正文（扩展退回占位文案），不影响配对本身。
    private func mirrorPushKey(_ credentials: Credentials?) {
        guard let pushKeyStore else { return }
        Self.mirrorPushKey(credentials, into: pushKeyStore)
    }

    nonisolated static func mirrorPushKey(_ credentials: Credentials?, into store: any PushKeyStore) {
        do {
            if let credentials {
                try store.save(credentials.pushKey)
            } else {
                try store.clear()
            }
        } catch {
            AppLog.app.error("同步共享推送密钥失败：\(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - 配对

    /// 解析输入框里的文字；成功后进入确认页。
    @discardableResult
    func submitPairingInput() -> Bool {
        preparePairing(from: pairingInput)
    }

    /// 解析扫码、粘贴得到的字符串；成功后进入确认页。
    @discardableResult
    func preparePairing(from text: String) -> Bool {
        guard pairingPhase != .pairing else { return false }
        do {
            let link = try PairingLink(string: text)
            pairingInputError = nil
            showPairingConfirmation(link)
            return true
        } catch {
            pairingInputError = ErrorText.pairingLink(error)
            return false
        }
    }

    func showPairingConfirmation(_ link: PairingLink) {
        // 配对进行中换链接会让确认页的按钮重新可点，并发跑出第二次配对。
        guard pairingPhase != .pairing else { return }
        pairingPhase = .idle
        pendingPairLink = link
    }

    func cancelPairing() {
        guard pairingPhase != .pairing else { return }
        pendingPairLink = nil
        pairingPhase = .idle
    }

    /// 用配对链接换凭据，存 Keychain，拉配置并首次同步，然后进主界面。
    func pair(link: PairingLink) async {
        guard pairingPhase != .pairing, isUnpaired else { return }
        pairingPhase = .pairing
        let credentials: Credentials
        do {
            credentials = try await pairer(link, UIDevice.current.name)
        } catch {
            AppLog.app.error("配对失败：\(String(describing: type(of: error)), privacy: .public)")
            pairingPhase = .failed(ErrorText.pairing(error))
            return
        }
        do {
            try credentialStore.save(credentials)
        } catch {
            AppLog.app.error("保存凭据失败：\(String(describing: error), privacy: .public)")
            // 配对码已经用掉，重试只会得到 bad_code；撤销刚建的设备，免得网关上留一条没人用的记录。
            await revoker(credentials)
            pairingPhase = .needsNewCode(localized("无法把凭据存进钥匙串。请在网关上重新生成二维码后再配对。"))
            return
        }
        mirrorPushKey(credentials)
        let session = Session.open(credentials: credentials, systemUI: makeSystemCallUI())
        // 新配对从空库开始，避免混进上一个网关的数据。
        await session.wipeLocalData()
        await session.bootstrap()
        pairingPhase = .idle
        pendingPairLink = nil
        pairingInput = ""
        pairingInputError = nil
        navigation.reset()
        install(session)
        onSessionChange?(.paired(session))
    }

    // MARK: - 解除配对

    /// 挂断通话、停掉会话、通知网关、清空本地数据和 Keychain，回到配对引导。
    func unpair() async {
        guard let session, !isUnpairing else { return }
        isUnpairing = true
        defer { isUnpairing = false }
        // 先挂断再吊销：吊销之后挂断请求会被 401 拒掉，服务端那通就没人收了。
        await session.endCallsBeforeUnpair()
        // 先停掉全部任务，免得吊销后的 401 又触发一遍"配对已失效"，也免得迟到的写入落在清库之后。
        await session.shutdown()
        let remoteError = await session.revokeOnGateway()
        await tearDown(session)
        state = .unpaired
        if let remoteError {
            notice = Notice(
                title: localized("已在本机解除配对"),
                message: localized("网关暂时连不上（\(remoteError)）。这台设备在网关上的记录需要在网关上删除。"))
        }
    }

    private func handleUnauthorized(_ session: Session) async {
        guard self.session === session, !isUnpairing else { return }
        isUnpairing = true
        defer { isUnpairing = false }
        await tearDown(session)
        state = .unpaired
        notice = Notice(title: localized("配对已失效"), message: localized("网关撤销了这台设备的授权。请在网关上重新生成二维码并配对。"))
    }

    /// 先等会话的全部任务结束，再清库：清完之后不能再有写入。
    private func tearDown(_ session: Session) async {
        await session.shutdown()
        await session.wipeLocalData()
        do {
            try credentialStore.clear()
        } catch {
            AppLog.app.error("删除凭据失败：\(String(describing: error), privacy: .public)")
        }
        mirrorPushKey(nil)
        MessagesUIState.shared.reset()
        navigation.reset()
        pairingPhase = .idle
        pendingPairLink = nil
        onSessionChange?(.ended)
    }

    // MARK: - VoIP 推送

    /// 推送到达时的状态。解除配对进行中按未配对处理：会话马上就要停掉了。
    var voipPushReadiness: VoIPPushReadiness {
        switch state {
        case .paired: isUnpairing ? .notPaired : .ready
        case .unpaired: .notPaired
        case .launching, .credentialsUnavailable: .unavailable
        }
    }

    // MARK: - 从系统发起的去电

    /// 从系统"最近通话"、通讯录或 Siri 回拨。和 app 内点按走同一个入口，前置检查照样只提示、可坚持。
    func handleStartCall(number: String) {
        guard let session, !isUnpairing else {
            switch state {
            case .launching, .credentialsUnavailable:
                notice = Notice(title: localized("暂时无法呼叫"), message: localized("暂时读不到配对信息。请解锁 iPhone 后再试。"))
            default:
                notice = Notice(title: localized("还没有配对"), message: localized("请先和家里的网关配对，再用 Simlink 打电话。"))
            }
            return
        }
        navigation.placeCall(to: number, in: session)
    }

    // MARK: - 外部事件

    func handleOpenURL(_ url: URL) {
        guard url.scheme?.lowercased() == PairingLink.scheme else { return }
        if url.host()?.lowercased() == DebugLinkGate.host {
            // 调试链接没打开开关时一律不理，不提示：免得网页借它探测 app。
            #if DEBUG
            if debugLinksEnabled { _ = handleDebugURL(url) }
            #endif
            return
        }
        do {
            let link = try PairingLink(url: url)
            if isPaired {
                notice = Notice(title: localized("已经配对过了"), message: localized("如需换一个网关，请先在设置里解除配对。"))
                return
            }
            if pairingPhase == .pairing {
                notice = Notice(title: localized("正在配对"), message: localized("请等这次配对完成。"))
                return
            }
            showPairingConfirmation(link)
        } catch {
            notice = Notice(title: localized("无法打开链接"), message: ErrorText.pairingLink(error))
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isForeground = true
            retryLoadingCredentials()
            session?.enterForeground()
            peers.refreshAuthorization()
        case .background:
            isForeground = false
            session?.enterBackground()
        default:
            break
        }
    }
}
