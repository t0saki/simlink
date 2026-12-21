import SimlinkCore
import SwiftUI

/// 配对确认：显示要连的网关，没有端到端加密、又指向公网的链接给醒目警告（transport.md 第 7 节；只警告不拦），
/// 点"配对"才真正发请求。
struct PairingConfirmView: View {
    let link: PairingLink

    @Environment(AppModel.self) private var app

    private var isPairing: Bool { app.pairingPhase == .pairing }

    /// 要醒目警告：没有 `k`（没有端到端加密）且指向公网，http 和 https 都算。
    private var needsWarning: Bool { link.isPlaintextToPublicHost }

    private var connectionText: String {
        if link.isSealed { return localized("已端到端加密") }
        return link.baseURL.scheme?.lowercased() == "https" ? localized("HTTPS（未端到端加密）") : localized("HTTP（未加密）")
    }

    var body: some View {
        Form {
            Section {
                // 只显示主机名：密封模式的根地址路径里有 phone-secret。
                LabeledContent("网关地址", value: link.baseURL.displayHost)
                LabeledContent("连接方式", value: connectionText)
            } footer: {
                Text("配对后，这台 iPhone 会通过这个网关收发短信、接打电话。")
            }

            if needsWarning {
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            if link.isInsecure {
                                Text("连接未加密").font(.headline)
                                Text("这个地址用明文 http 指向公网。设备凭据和短信内容会以明文经过网络，可能被他人截获。请在网关上启用 HTTPS 后重新生成二维码。")
                                    .font(.subheadline)
                            } else {
                                Text("没有端到端加密").font(.headline)
                                Text("这个配对链接没有网关的加密密钥，短信和通话内容只靠 HTTPS 保护，经过的反向代理或中转服务器都能看到。建议在网关上生成带加密密钥的二维码再配对。")
                                    .font(.subheadline)
                            }
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .foregroundStyle(link.isInsecure ? Color.red : Color.orange)
                }
            }

            Section {
                if case .needsNewCode = app.pairingPhase {
                    // 配对码已被用掉，同一个链接重试必然失败，只给"返回"。
                    Button("返回") { app.cancelPairing() }
                        .frame(maxWidth: .infinity)
                } else {
                    Button {
                        Task { await app.pair(link: link) }
                    } label: {
                        HStack {
                            Spacer()
                            if isPairing {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text("正在配对…")
                            } else if case .failed = app.pairingPhase {
                                Text("重试")
                            } else {
                                Text(needsWarning ? "仍然配对" : "配对")
                            }
                            Spacer()
                        }
                        .fontWeight(.semibold)
                    }
                    .disabled(isPairing)
                    .tint(needsWarning ? .red : .accentColor)
                }
            } footer: {
                switch app.pairingPhase {
                case .failed(let message), .needsNewCode(let message):
                    Label(message, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                case .pairing:
                    Text("配对成功后会先同步一次短信和通话记录。")
                case .idle:
                    EmptyView()
                }
            }
        }
        .navigationTitle("确认配对")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isPairing)
        .interactiveDismissDisabled(isPairing)
        .onDisappear {
            // 用户返回了（不是配对成功离开）：清掉失败状态，下次进来是干净的。
            if !app.isPaired, app.pairingPhase != .pairing { app.cancelPairing() }
        }
    }
}

#Preview("确认（公网明文）") {
    let link = PairingLink(baseURL: URL(string: "http://gw.example.com:8080")!, code: "abc")
    NavigationStack {
        PairingConfirmView(link: link)
    }
    .environment(AppModel(credentialStore: InMemoryCredentialStore()))
}
