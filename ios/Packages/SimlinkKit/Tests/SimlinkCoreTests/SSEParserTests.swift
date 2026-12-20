import Foundation
import Testing
@testable import SimlinkCore

@Suite("SSEParser")
struct SSEParserTests {
    typealias E = SSEParser.Event

    func parse(_ text: String) -> [E] {
        var p = SSEParser()
        return p.feed(Array(text.utf8))
    }

    /// 同一段输入逐字节喂，结果必须和整块喂一样。
    func parseByteByByte(_ text: String) -> [E] {
        var p = SSEParser()
        var out: [E] = []
        for b in text.utf8 { out += p.feed([b]) }
        return out
    }

    @Test func singleEvent() {
        let text = "event: sync\ndata: {\"seq\":5}\n\n"
        #expect(parse(text) == [E(event: "sync", data: #"{"seq":5}"#)])
    }

    @Test func commentsAndKeepaliveAreIgnored() {
        let text = ": connected\n\n: keepalive\n\nevent: sync\ndata: 1\n\n: keepalive\n\n"
        #expect(parse(text) == [E(event: "sync", data: "1")])
    }

    @Test func multiLineDataJoinedWithNewline() {
        let text = "data: line1\ndata: line2\ndata:\ndata: line4\n\n"
        #expect(parse(text) == [E(event: "message", data: "line1\nline2\n\nline4")])
    }

    @Test(arguments: ["\r\n", "\r", "\n"])
    func lineEndings(nl: String) {
        let text = "event: a\(nl)data: x\(nl)\(nl)event: b\(nl)data: y\(nl)\(nl)"
        let expected = [E(event: "a", data: "x"), E(event: "b", data: "y")]
        #expect(parse(text) == expected)
        #expect(parseByteByByte(text) == expected)
    }

    @Test func crlfSplitAcrossChunks() {
        var p = SSEParser()
        var out = p.feed(Array("data: x\r".utf8))
        out += p.feed(Array("\n\r".utf8))
        out += p.feed(Array("\ndata: y\r\n\r\n".utf8))
        #expect(out == [E(data: "x"), E(data: "y")])
    }

    @Test func utf8SplitAcrossChunks() {
        let bytes = Array("event: call\ndata: {\"peer\":\"未知号码\"}\n\n".utf8)
        var p = SSEParser()
        var out: [E] = []
        for chunk in stride(from: 0, to: bytes.count, by: 5).map({ bytes[$0..<min($0 + 5, bytes.count)] }) {
            out += p.feed(chunk)
        }
        #expect(out == [E(event: "call", data: #"{"peer":"未知号码"}"#)])
    }

    @Test func eventTypeResetsAfterDispatch() {
        let text = "event: status\ndata: a\n\ndata: b\n\n"
        #expect(parse(text) == [E(event: "status", data: "a"), E(event: "message", data: "b")])
    }

    @Test func blankLineWithoutDataDoesNotDispatch() {
        let text = "event: sync\n\ndata: z\n\n"
        // event 字段在空行时被丢弃，下一个事件回到默认类型。
        #expect(parse(text) == [E(event: "message", data: "z")])
    }

    @Test func onlyOneLeadingSpaceIsStripped() {
        #expect(parse("data:  two\n\n") == [E(data: " two")])
        #expect(parse("data:none\n\n") == [E(data: "none")])
    }

    @Test func fieldWithoutColon() {
        #expect(parse("data\n\n") == [E(data: "")])
    }

    @Test func unknownFieldsAndRetryIgnored() {
        #expect(parse("retry: 1000\nfoo: bar\ndata: x\n\n") == [E(data: "x")])
    }

    @Test func idField() {
        #expect(parse("id: 7\ndata: x\n\n") == [E(data: "x", id: "7")])
    }

    @Test func incompleteEventIsHeldUntilBlankLine() {
        var p = SSEParser()
        #expect(p.feed(Array("event: sync\ndata: 1\n".utf8)).isEmpty)
        #expect(p.feed(Array("\n".utf8)) == [E(event: "sync", data: "1")])
    }

    @Test func resetDropsPartialEvent() {
        var p = SSEParser()
        _ = p.feed(Array("event: sync\ndata: 1\n".utf8))
        p.reset()
        #expect(p.feed(Array("\n".utf8)).isEmpty)
    }

    @Test func leadingBOMIsStripped() {
        let bytes: [UInt8] = [0xEF, 0xBB, 0xBF] + Array("data: x\n\n".utf8)
        var p = SSEParser()
        #expect(p.feed(bytes) == [E(data: "x")])
    }

    @Test func feedLineAPI() {
        var p = SSEParser()
        #expect(p.feed(line: "event: sync") == nil)
        #expect(p.feed(line: ": keepalive") == nil)
        #expect(p.feed(line: "data: 3") == nil)
        #expect(p.feed(line: "") == E(event: "sync", data: "3"))
    }
}
