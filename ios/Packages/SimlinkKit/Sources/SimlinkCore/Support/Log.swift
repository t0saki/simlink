import Foundation
import os

// 日志约束：不记短信正文、完整号码、token、密码。号码最多留后 4 位（用 `LogRedaction.number`）。

enum Log {
    static let subsystem = "SimlinkKit"
    static let gateway = Logger(subsystem: subsystem, category: "gateway")
    static let stream = Logger(subsystem: subsystem, category: "stream")
    static let pairing = Logger(subsystem: subsystem, category: "pairing")
    static let keychain = Logger(subsystem: subsystem, category: "keychain")
}

/// 日志脱敏工具。其他 target 写日志时也用它，保证口径一致。
public enum LogRedaction {
    /// 号码只保留后 4 位数字，如 `+8613800138000` → `…8000`；空串显示为 `<hidden>`。
    /// 字母发件人（`Apple`）不算隐私，但为了口径一致也只留后 4 个字符。
    public static func number(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "<hidden>" }
        return "…" + String(trimmed.suffix(4))
    }
}
