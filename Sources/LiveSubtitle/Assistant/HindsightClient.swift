import Foundation

/// 本机(或局域网)Hindsight 记忆服务的最小客户端:健康检查、列 bank、recall、retain。
/// 接口形状按 2026-12-21 本机 Hindsight 1.3.3 实测(见 docs/architecture.md「会议助手」)。
struct HindsightClient: Sendable {
    let baseURL: URL
    let bank: String
    var session: URLSession = .shared

    enum HindsightError: Error, Equatable {
        case badURL(String)
        case emptyBank
        case http(Int, String)
        case badResponse(String)
    }

    /// 一条召回到的记忆。只取会议助手用得上的字段。
    struct Memory: Sendable, Equatable, Decodable {
        let text: String
        let type: String?
        let context: String?
        let tags: [String]?
        let documentID: String?

        enum CodingKeys: String, CodingKey {
            case text, type, context, tags
            case documentID = "document_id"
        }
    }

    /// 用户填的地址可能带不带尾斜杠、带不带 http://,统一成可用的 URL。
    init(baseURL raw: String, bank: String, session: URLSession = .shared) throws {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if !s.isEmpty, !s.contains("://") { s = "http://" + s }
        guard let url = URL(string: s), let scheme = url.scheme, ["http", "https"].contains(scheme),
              url.host() != nil else {
            throw HindsightError.badURL(raw)
        }
        self.baseURL = url
        self.bank = bank.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
    }

    // MARK: - API

    func health() async throws {
        var request = URLRequest(url: baseURL.appending(path: "health"))
        request.timeoutInterval = 5
        _ = try await send(request)
    }

    func listBanks() async throws -> [String] {
        struct Banks: Decodable { struct Bank: Decodable { let bank_id: String }; let banks: [Bank] }
        var request = URLRequest(url: baseURL.appending(path: "v1/default/banks"))
        request.timeoutInterval = 10
        let data = try await send(request)
        guard let banks = try? JSONDecoder().decode(Banks.self, from: data) else {
            throw HindsightError.badResponse("bank 列表解析失败")
        }
        return banks.banks.map(\.bank_id)
    }

    /// 按 query 召回记忆。`tags` 为空 = 不过滤。预算用 low:会中每十几秒一次,要快。
    func recall(query: String, tags: [String], maxTokens: Int = 1200, limit: Int = 8) async throws -> [Memory] {
        struct Results: Decodable { let results: [Memory] }
        var body: [String: Any] = ["query": query, "max_tokens": maxTokens, "budget": "low"]
        if !tags.isEmpty {
            body["tags"] = tags
            body["tags_match"] = "any"
        }
        let request = try makeRequest(path: "memories/recall", body: body, timeout: 10)
        let data = try await send(request)
        guard let parsed = try? JSONDecoder().decode(Results.self, from: data) else {
            throw HindsightError.badResponse("recall 响应解析失败")
        }
        return Array(parsed.results.filter { !$0.text.isEmpty }.prefix(limit))
    }

    /// 写一条文档进记忆。`async = true`:Hindsight 后台抽事实,这里不等(抽取要调它自己的大模型,可达数十秒)。
    func retain(content: String, context: String, documentID: String, tags: [String]) async throws {
        var item: [String: Any] = ["content": content, "context": context, "document_id": documentID]
        if !tags.isEmpty { item["tags"] = tags }
        let request = try makeRequest(path: "memories", body: ["items": [item], "async": true], timeout: 30)
        _ = try await send(request)
    }

    // MARK: - 内部

    /// bank 级接口的 URL。bank id 形如 `coding-agent::main`,按 path 段编码(`:` 在 path 里合法,原样保留)。
    func bankURL(_ path: String) throws -> URL {
        guard !bank.isEmpty else { throw HindsightError.emptyBank }
        return baseURL.appending(path: "v1/default/banks").appending(component: bank).appending(path: path)
    }

    func makeRequest(path: String, body: [String: Any], timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: try bankURL(path))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HindsightError.badResponse("非 HTTP 响应") }
        guard (200..<300).contains(http.statusCode) else {
            throw HindsightError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    static func shortReason(_ error: Error) -> String {
        if let e = error as? HindsightError {
            switch e {
            case .badURL(let s): return "地址无效:\(s)"
            case .emptyBank: return "未设置 bank"
            case .http(404, _): return "bank 不存在或接口不对(HTTP 404)"
            case .http(let code, _): return "HTTP \(code)"
            case .badResponse(let s): return s
            }
        }
        return (error as NSError).localizedDescription
    }
}
