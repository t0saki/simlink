import AVFoundation
import SimlinkCore
import SwiftUI
import UIKit

/// 未配对时的引导：扫二维码或粘贴配对链接 → 确认页 → 配对。
struct PairingFlowView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        NavigationStack {
            PairingIntroView()
                .navigationDestination(item: $app.pendingPairLink) { link in
                    PairingConfirmView(link: link)
                }
        }
    }
}

private struct PairingIntroView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @FocusState private var isInputFocused: Bool
    /// 相机权限。从设置回来时刷新。
    @State private var cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var showsCameraDenied = false

    private var isCameraBlocked: Bool {
        cameraStatus == .denied || cameraStatus == .restricted
    }

    var body: some View {
        @Bindable var app = app
        Form {
            Section {
                VStack(spacing: 12) {
                    Image(systemName: "simcard.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text("连接家里的网关")
                        .font(.title2.bold())
                    Text("在网关上生成配对二维码，扫一下就能用这台 iPhone 收发那张卡的短信、接打电话。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section {
                Button {
                    Task { await startScanning() }
                } label: {
                    Label("扫描配对二维码", systemImage: "qrcode.viewfinder")
                        // Form 里禁用的按钮文字不会自动变灰，手动标出来。
                        .foregroundStyle(QRScannerView.isSupported ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
                .disabled(!QRScannerView.isSupported)
            } footer: {
                if !QRScannerView.isSupported {
                    Text("这台设备不支持扫码（模拟器或较老的机型），请用下面的方式粘贴配对链接。")
                } else if isCameraBlocked {
                    Text("没有使用相机的权限。可以在系统设置里允许 Simlink 使用相机，或用下面的方式粘贴配对链接。")
                }
            }

            Section {
                TextField("simlink://pair?…", text: $app.pairingInput, axis: .vertical)
                    .lineLimit(1...4)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($isInputFocused)
                    .onSubmit { app.submitPairingInput() }
                    .onChange(of: app.pairingInput) { app.pairingInputError = nil }
                HStack {
                    PasteButton(payloadType: String.self) { strings in
                        guard let text = strings.first else { return }
                        app.pairingInput = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        app.submitPairingInput()
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.capsule)
                    Spacer()
                    Button("继续") {
                        isInputFocused = false
                        app.submitPairingInput()
                    }
                    .disabled(app.pairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("粘贴配对链接")
            } footer: {
                if let error = app.pairingInputError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                } else {
                    Text("链接以 simlink://pair 开头，在网关的配对页面可以复制。")
                }
            }
        }
        .navigationTitle("Simlink")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $app.isScannerPresented) {
            PairingScannerSheet()
        }
        .alert(cameraStatus == .restricted ? "相机被限制" : "需要相机权限", isPresented: $showsCameraDenied) {
            if cameraStatus == .denied {
                Button("去设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(cameraStatus == .restricted
                 ? "这台设备限制了相机（比如屏幕使用时间）。请用粘贴配对链接的方式配对。"
                 : "扫描配对二维码要用相机。请在设置里允许 Simlink 使用相机，或用粘贴配对链接的方式配对。")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { cameraStatus = AVCaptureDevice.authorizationStatus(for: .video) }
        }
    }

    /// 点扫码：没问过就先申请相机权限，被拒过就引导去设置。
    private func startScanning() async {
        cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
        switch cameraStatus {
        case .authorized:
            app.isScannerPresented = true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
            if granted { app.isScannerPresented = true }
        default:
            showsCameraDenied = true
        }
    }
}

/// 全屏扫码页。扫到 simlink 配对链接就关闭并进入确认页。
private struct PairingScannerSheet: View {
    @Environment(AppModel.self) private var app
    @State private var lastRejected: String?

    var body: some View {
        NavigationStack {
            QRScannerView { payload in
                if app.preparePairing(from: payload) {
                    Haptics.success()
                    app.isScannerPresented = false
                } else if lastRejected != payload {
                    lastRejected = payload
                    Haptics.warning()
                }
            }
            .ignoresSafeArea()
            .overlay(alignment: .bottom) {
                Text(lastRejected == nil ? localized("对准网关上的配对二维码") : (app.pairingInputError ?? localized("不是配对二维码")))
                    .font(.callout)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: .capsule)
                    .padding(.bottom, 40)
            }
            .navigationTitle("扫描二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { app.isScannerPresented = false }
                }
            }
        }
    }
}

#Preview("配对引导") {
    PairingFlowView()
        .environment(AppModel(credentialStore: InMemoryCredentialStore()))
}
