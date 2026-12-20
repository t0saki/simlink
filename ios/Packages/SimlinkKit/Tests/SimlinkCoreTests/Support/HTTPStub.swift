import Foundation
import Synchronization
@testable import SimlinkCore

/// URLProtocol 桩。Swift Testing 默认并行跑测试，所以按 host 分发：每个 `HTTPStub` 用一个独占的随机 host。
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    static let registry = Mutex<[String: HTTPStub]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host() ?? ""
        guard let stub = Self.registry.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        var recorded = request
        // URLSession 会把 httpBody 转成 httpBodyStream，这里读回来方便断言。
        if recorded.httpBody == nil, let stream = request.httpBodyStream {
            recorded.httpBody = Self.read(stream)
        }
        stub.record(recorded)
        switch stub.respond(recorded) {
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .success(let r):
            let resp = HTTPURLResponse(url: request.url!, statusCode: r.status, httpVersion: "HTTP/1.1", headerFields: r.headers)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            for chunk in r.chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }
}

struct StubResponse: Sendable {
    var status: Int
    var headers: [String: String]
    var chunks: [Data]

    static func json(_ status: Int, _ body: String) -> StubResponse {
        StubResponse(status: status, headers: ["Content-Type": "application/json"], chunks: [Data(body.utf8)])
    }

    static func empty(_ status: Int = 204) -> StubResponse {
        StubResponse(status: status, headers: [:], chunks: [])
    }
}

/// 一个测试用的假服务端。用完调 `close()`（或者不调也行，host 是随机的不会冲突）。
final class HTTPStub: Sendable {
    typealias Responder = @Sendable (URLRequest) -> Result<StubResponse, URLError>

    let host: String
    private let responder: Mutex<Responder>
    private let recorded = Mutex<[URLRequest]>([])

    init(_ responder: @escaping Responder) {
        host = "t\(UUID().uuidString.prefix(8).lowercased()).test"
        self.responder = Mutex(responder)
        StubURLProtocol.registry.withLock { $0[host] = self }
    }

    convenience init(_ response: StubResponse) {
        self.init { _ in .success(response) }
    }

    convenience init(error: URLError) {
        self.init { _ in .failure(error) }
    }

    deinit {
        let host = host
        StubURLProtocol.registry.withLock { _ = $0.removeValue(forKey: host) }
    }

    var baseURL: URL { URL(string: "https://\(host)")! }

    var requests: [URLRequest] { recorded.withLock { $0 } }
    var lastRequest: URLRequest? { requests.last }

    func record(_ r: URLRequest) { recorded.withLock { $0.append(r) } }
    func respond(_ r: URLRequest) -> Result<StubResponse, URLError> { responder.withLock { $0 }(r) }

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: c)
    }()

    func credentials(token: String = "tok-123", baseURL: URL? = nil) -> Credentials {
        Credentials(baseURL: baseURL ?? self.baseURL, deviceID: "d_1", token: token, pushKey: "a2V5")
    }

    func client(token: String = "tok-123", baseURL: URL? = nil) -> HTTPGatewayClient {
        HTTPGatewayClient(credentials: credentials(token: token, baseURL: baseURL), session: Self.session)
    }
}

extension URLRequest {
    /// 请求体解析成 JSON 对象，方便断言字段。
    var jsonBody: [String: Any]? {
        guard let httpBody, let obj = try? JSONSerialization.jsonObject(with: httpBody) else { return nil }
        return obj as? [String: Any]
    }
}
