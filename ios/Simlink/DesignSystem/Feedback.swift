import UIKit
import UniformTypeIdentifiers

/// 触感反馈。视图里优先用 SwiftUI 的 `.sensoryFeedback`；这里给非视图代码（模型、回调）用。
enum Haptics {
    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func warning() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    static func error() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }

    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

/// 剪贴板。只写不读：读剪贴板会弹系统的粘贴授权，要读请用 SwiftUI 的 `PasteButton`。
enum Clipboard {
    static func copy(_ text: String) {
        UIPasteboard.general.string = text
    }

    /// 复制验证码这类敏感、短时效的内容：不经"通用剪贴板"同步到其他设备，过一会儿自动清掉。
    static func copySensitive(_ text: String, expiresAfter seconds: TimeInterval = 600) {
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(seconds)]
        )
    }
}
