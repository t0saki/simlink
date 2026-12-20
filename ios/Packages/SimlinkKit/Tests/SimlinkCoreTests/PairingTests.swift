import Foundation
import Testing
@testable import SimlinkCore

@Suite("PairingLink")
struct PairingLinkTests {
    /// mock 启动时打印的真实链接。
    static let mockLink = "simlink://pair?u=aHR0cDovLzEyNy4wLjAuMToxODc4Nw&c=mock-pair-code"

    @Test func parsesMockLink() throws {
        let link = try PairingLink(string: Self.mockLink)
        #expect(link.baseURL == URL(string: "http://127.0.0.1:18787"))
        #expect(link.code == "mock-pair-code")
        #expect(!link.isInsecure)
    }

    @Test func toleratesWhitespaceAndNewlines() throws {
        let link = try PairingLink(string: "  \n\(Self.mockLink)\n\t ")
        #expect(link.code == "mock-pair-code")
    }

    @Test func parsesFromURLAndUppercaseScheme() throws {
        let link = try PairingLink(url: URL(string: "SIMLINK://pair?u=aHR0cDovLzEyNy4wLjAuMToxODc4Nw&c=x")!)
        #expect(link.code == "x")
    }

    @Test(arguments: [
        "aHR0cHM6Ly9ndy5leGFtcGxlLmNvbTo4NDQzL2Fw",   // base64url 无填充：https://gw.example.com:8443/ap
        "aHR0cHM6Ly9ndy5leGFtcGxlLmNvbTo4NDQzL2Fw==", // 标准填充（这里多余的填充也容忍）
    ])
    func base64urlVariants(u: String) throws {
        let link = try PairingLink(string: "simlink://pair?u=\(u)&c=abc")
        #expect(link.baseURL.absoluteString == "https://gw.example.com:8443/ap")
        #expect(!link.isInsecure)
    }

    @Test(arguments: [
        "aHR0cHM6Ly9ndy5leGFtcGxlLmNvbS9-fn4",    // base64url 字母表（`-`），无填充
        "aHR0cHM6Ly9ndy5leGFtcGxlLmNvbS9+fn4=",   // 标准字母表（`+`），有填充
    ])
    func base64urlAlphabet(u: String) throws {
        let link = try PairingLink(string: "simlink://pair?u=\(u)&c=abc")
        #expect(link.baseURL.absoluteString == "https://gw.example.com/~~~")
    }

    @Test func baseURLWithQueryIsRejected() {
        let u = PairingLink.base64url("https://gw.example.com/x?a=1")
        #expect(throws: PairingLink.ParseError.invalidBaseURL) {
            try PairingLink(string: "simlink://pair?u=\(u)&c=abc")
        }
    }

    @Test func trailingSlashIsRemoved() throws {
        let u = PairingLink.base64url("https://gw.example.com/")
        let link = try PairingLink(string: "simlink://pair?u=\(u)&c=abc")
        #expect(link.baseURL.absoluteString == "https://gw.example.com")
    }

    @Test(arguments: [
        ("", PairingLink.ParseError.notALink),
        ("   ", .notALink),
        ("https://gw.example.com/pair?u=x&c=y", .wrongScheme("https")),
        ("simgw://pair?u=aHR0cDovLzEyNy4wLjAuMTo4Nzg3&c=x", .wrongScheme("simgw")),
        ("simlink://login?u=aHR0cDovLzEyNy4wLjAuMTo4Nzg3&c=x", .unsupportedAction("login")),
        ("simlink://pair?c=x", .missingBaseURL),
        ("simlink://pair?u=&c=x", .missingBaseURL),
        ("simlink://pair?u=!!!&c=x", .invalidBaseURL),
        ("simlink://pair?u=Zm9vYmFy&c=x", .invalidBaseURL),           // "foobar"
        ("simlink://pair?u=ZnRwOi8vaG9zdA&c=x", .invalidBaseURL),      // "ftp://host"
        ("simlink://pair?u=aHR0cDovLzEyNy4wLjAuMTo4Nzg3", .missingCode),
        ("simlink://pair?u=aHR0cDovLzEyNy4wLjAuMTo4Nzg3&c=", .missingCode),
    ])
    func parseErrors(input: String, expected: PairingLink.ParseError) {
        #expect(throws: expected) {
            try PairingLink(string: input)
        }
    }

    @Test(arguments: [
        ("http://127.0.0.1:8787", false),
        ("http://127.8.9.1", false),
        ("http://localhost:8787", false),
        ("http://dev.localhost", false),
        ("http://my-mac.local:8787", false),
        ("http://192.168.1.20:8787", false),
        ("http://10.0.0.5", false),
        ("http://172.16.0.1", false),
        ("http://172.31.255.255", false),
        ("http://169.254.1.1", false),
        ("http://[::1]:8787", false),
        ("http://[fd12:3456::1]:8787", false),
        ("http://[fe80::1]", false),
        ("http://172.32.0.1", true),
        ("http://8.8.8.8", true),
        ("http://192.169.1.1", true),
        ("http://gw.example.com", true),
        ("http://[2001:db8::1]", true),
        ("https://gw.example.com", false),
        ("https://8.8.8.8", false),
    ])
    func insecure(url: String, expected: Bool) {
        let link = PairingLink(baseURL: URL(string: url)!, code: "c")
        #expect(link.isInsecure == expected)
    }

    @Test func urlRoundTrip() throws {
        let original = PairingLink(baseURL: URL(string: "https://gw.example.com:8443/gw")!, code: "Abc-123_x")
        let parsed = try PairingLink(url: original.url)
        #expect(parsed == original)
        #expect(original.url.scheme == "simlink")
    }
}

@Suite("Pairing")
struct PairingTests {
    @Test func pairSuccess() async throws {
        let stub = HTTPStub(.json(200, Fixtures.pair))
        let link = PairingLink(baseURL: stub.baseURL, code: "mock-pair-code")
        let creds = try await Pairing.pair(link: link, deviceName: "我的 iPhone", session: HTTPStub.session)

        let r = try #require(stub.lastRequest)
        #expect(r.httpMethod == "POST")
        #expect(r.url?.path() == "/v1/pair")
        #expect(r.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try #require(r.jsonBody)
        #expect(body["code"] as? String == "mock-pair-code")
        #expect(body["device_name"] as? String == "我的 iPhone")

        #expect(creds == Credentials(
            baseURL: stub.baseURL, deviceID: "d_3c04d30a143a",
            token: "2jWo0-0IoDmRBzrR58vsnxP59nA4mWmu9LMGlA-uCWg",
            pushKey: "Exxpwtc6RLMFMfsR7DVuU6Z0rqpou9lNpdhCtAWiLp8="
        ))
    }

    @Test func badCode() async throws {
        let stub = HTTPStub(.json(400, #"{"error": {"code": "bad_code", "message": "配对码无效或已过期"}}"#))
        let link = PairingLink(baseURL: stub.baseURL, code: "wrong")
        await #expect(throws: GatewayError.server(status: 400, code: "bad_code", message: "配对码无效或已过期")) {
            _ = try await Pairing.pair(link: link, deviceName: "x", session: HTTPStub.session)
        }
    }
}
