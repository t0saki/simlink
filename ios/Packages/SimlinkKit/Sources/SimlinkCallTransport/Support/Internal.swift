import os

// 日志约束同 SimlinkCore：callID 只留前 8 位，不记号码（用 `LogRedaction.number`）、token、密钥，
// 也不记通道地址（密封模式下路径里有 phone-secret）。音频内容当然不记。

enum CallTransportLog {
    static let transport = Logger(subsystem: "SimlinkKit", category: "calls.gateway")
    static let channel = Logger(subsystem: "SimlinkKit", category: "calls.channel")
}
