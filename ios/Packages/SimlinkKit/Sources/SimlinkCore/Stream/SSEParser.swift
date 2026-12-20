import Foundation

/// Server-Sent Events 的增量解析器（按 WHATWG 规范的子集）。
///
/// 字节可以任意切块喂进来：行结束符 LF / CRLF / CR 都认，CR 和 LF 被切在两块里也没问题；
/// 多字节 UTF-8 字符被切开也没问题（按整行解码）。注释行（`: keepalive`）忽略，
/// 多行 `data:` 用 `\n` 拼接，空行派发事件。`retry:` 字段忽略（重连节奏由客户端自己定）。
public struct SSEParser: Sendable {
    public struct Event: Hashable, Sendable {
        /// `event:` 字段；没写时是 `message`。
        public var event: String
        public var data: String
        /// `id:` 字段（目前服务端不用）。
        public var id: String?

        public init(event: String = "message", data: String, id: String? = nil) {
            self.event = event
            self.data = data
            self.id = id
        }
    }

    private var lineBuffer: [UInt8] = []
    private var lastWasCR = false
    private var sawFirstLine = false
    private var eventType = ""
    private var dataBuffer = ""
    private var hasData = false
    private var lastEventID: String?
    /// 是否已经收到过一条完整的注释行或事件。只收到响应头、半行字节都不算。
    public private(set) var sawMessage = false

    public init() {}

    /// 喂一块字节，返回这块里凑齐的事件。
    public mutating func feed(_ bytes: some Sequence<UInt8>) -> [Event] {
        var out: [Event] = []
        for b in bytes {
            switch b {
            case 0x0A: // LF
                if lastWasCR {
                    lastWasCR = false // CRLF 的 LF 部分，行已经在 CR 时结束了
                    continue
                }
                if let e = endLine() { out.append(e) }
            case 0x0D: // CR
                lastWasCR = true
                if let e = endLine() { out.append(e) }
            default:
                lastWasCR = false
                lineBuffer.append(b)
            }
        }
        return out
    }

    /// 喂一行（不含行结束符）。返回这一行触发派发的事件（只有空行会派发）。
    public mutating func feed(line: String) -> Event? {
        process(line: line)
    }

    /// 连接断开时调用：规范规定没以空行结束的半个事件丢弃。清空状态以便复用。
    public mutating func reset() {
        self = SSEParser()
    }

    // MARK: - 内部

    private mutating func endLine() -> Event? {
        var bytes = lineBuffer
        lineBuffer.removeAll(keepingCapacity: true)
        // 流开头的 UTF-8 BOM 去掉。
        if !sawFirstLine {
            sawFirstLine = true
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        }
        return process(line: String(decoding: bytes, as: UTF8.self))
    }

    private mutating func process(line: String) -> Event? {
        if line.isEmpty { return dispatch() }
        if line.hasPrefix(":") {
            sawMessage = true
            return nil
        }

        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = line[...]
            value = ""
        }

        switch field {
        case "event":
            eventType = String(value)
        case "data":
            if hasData { dataBuffer += "\n" }
            dataBuffer += value
            hasData = true
        case "id":
            if !value.contains("\0") { lastEventID = String(value) }
        default:
            break // retry 和未知字段忽略
        }
        return nil
    }

    private mutating func dispatch() -> Event? {
        defer {
            eventType = ""
            dataBuffer = ""
            hasData = false
        }
        guard hasData else { return nil }
        sawMessage = true
        return Event(event: eventType.isEmpty ? "message" : eventType, data: dataBuffer, id: lastEventID)
    }
}
