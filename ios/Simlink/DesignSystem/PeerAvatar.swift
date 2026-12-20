import SimlinkCore
import SwiftUI

/// 会话列表、通话记录、对话页顶部用的圆形头像。
///
/// - 通讯录里有的：姓名首字。
/// - 手机号 / 固话 / 国际号码：人形图标。
/// - 服务短号（95588）：楼宇图标；短信通道号（1069…）：消息图标。
/// - 字母发件人（Apple）：首字母。
/// - 隐藏号码：问号。
///
/// 底色按 peer 稳定散列到一组柔和的系统色，同一个号码每次都是同一个颜色。
/// 需要环境里有 `PeerDirectory`。头像本身对 VoiceOver 隐藏，名字由所在的行朗读。
struct PeerAvatar: View {
    let peer: PeerID
    @ScaledMetric private var size: CGFloat

    @Environment(PeerDirectory.self) private var directory
    @Environment(\.backgroundProminence) private var backgroundProminence

    /// - Parameter size: 直径（会随动态字体缩放）。列表行常用 40，对话页顶部 56–80。
    init(peer: PeerID, size: CGFloat = 40) {
        self.peer = peer
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        let content = AvatarContent(peer: peer, contactName: directory.contactName(for: peer))
        // 选中的列表行是强调色底，改用白色，免得蓝头像融进背景。
        let tint = backgroundProminence == .increased ? Color.white : content.tint
        ZStack {
            Circle().fill(tint.opacity(0.2))
            switch content.glyph {
            case .text(let text):
                Text(text)
                    .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .padding(size * 0.12)
            case .symbol(let name):
                Image(systemName: name)
                    .font(.system(size: size * 0.44, weight: .medium))
            }
        }
        .foregroundStyle(tint)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// 头像里显示什么。纯函数，便于测试。
nonisolated struct AvatarContent: Equatable {
    enum Glyph: Equatable {
        case text(String)
        case symbol(String)
    }

    let glyph: Glyph
    let tint: Color

    init(peer: PeerID, contactName: String?) {
        let kind = Peer(peer).kind
        if kind == .hidden {
            glyph = .symbol("questionmark")
            tint = .gray
            return
        }
        tint = Self.palette[Int(Self.stableHash(peer) % UInt32(Self.palette.count))]
        if let first = contactName?.trimmingCharacters(in: .whitespaces).first {
            glyph = .text(String(first).uppercased())
            return
        }
        switch kind {
        case .alphanumeric:
            glyph = peer.trimmingCharacters(in: .whitespaces).first.map { .text(String($0).uppercased()) }
                ?? .symbol("textformat")
        case .shortCode:
            glyph = .symbol("building.2.fill")
        case .smsChannel:
            glyph = .symbol("message.fill")
        case .mobile, .landline, .international, .hidden:
            glyph = .symbol("person.fill")
        }
    }

    /// 柔和、深浅色下都清楚的系统色。顺序固定，不要随意调整（会让所有人的头像换色）。
    static let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal, .indigo, .mint, .cyan, .brown]

    /// FNV-1a。`hashValue` 每次启动都会变，不能用。
    static func stableHash(_ s: String) -> UInt32 {
        var h: UInt32 = 2_166_136_261
        for byte in s.utf8 {
            h ^= UInt32(byte)
            h = h &* 16_777_619
        }
        return h
    }
}

#Preview("各类头像") {
    let peers = ["+8613800138000", "+8613912345678", "95588", "106980095588", "Apple", "", "+6591234567"]
    List(peers, id: \.self) { peer in
        HStack(spacing: 12) {
            PeerAvatar(peer: peer)
            Text(Peer(peer).displayNumber)
        }
    }
    .environment(PeerDirectory(previewContacts: ["13912345678": "张伟"]))
}
