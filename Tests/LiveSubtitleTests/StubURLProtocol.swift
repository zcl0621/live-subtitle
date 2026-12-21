import Foundation

/// 拦截 URLSession 请求的测试桩。每个测试用 `StubURLProtocol.session(handler:)` 拿一个独立 session,
/// handler 按请求返回 (状态码, body);所有请求(带上读出来的 body)记在 `requests` 里。
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data) -> (Int, Data)

    /// 测试串行跑(XCTest 默认),用一把锁护住就够了。
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var recorded: [String: [(URLRequest, Data)]] = [:]

    private static let tokenHeader = "X-Stub-Token"

    /// 新建一个只走桩的 session。token 把不同测试的 handler 和记录隔开。
    static func session(handler: @escaping Handler) -> (URLSession, String) {
        let token = UUID().uuidString
        lock.withLock { handlers[token] = handler; recorded[token] = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.httpAdditionalHeaders = [tokenHeader: token]
        return (URLSession(configuration: config), token)
    }

    static func requests(_ token: String) -> [(URLRequest, Data)] {
        lock.withLock { recorded[token] ?? [] }
    }

    static func json(_ obj: Any) -> Data { try! JSONSerialization.data(withJSONObject: obj) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let token = request.value(forHTTPHeaderField: Self.tokenHeader) ?? ""
        let body = Self.readBody(request)
        let handler = Self.lock.withLock { () -> Handler? in
            Self.recorded[token, default: []].append((request, body))
            return Self.handlers[token]
        }
        let (status, data) = handler?(request, body) ?? (500, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession 把 httpBody 转成了 stream,得自己读出来。
    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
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

extension Data {
    /// 测试里读请求 body 用。
    var jsonObject: [String: Any] { (try? JSONSerialization.jsonObject(with: self)) as? [String: Any] ?? [:] }
}
