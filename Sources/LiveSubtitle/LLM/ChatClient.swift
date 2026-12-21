import Foundation

/// 可选的大模型来源。两家都是 OpenAI 兼容的 chat/completions,差别只在地址、默认模型和几个额外字段。
enum LLMProvider: String, Sendable, CaseIterable {
    case deepSeek
    case openCodeGo

    var displayName: String {
        switch self {
        case .deepSeek: "DeepSeek"
        case .openCodeGo: "OpenCode Go"
        }
    }

    /// 对话接口。Go 的对话走 `/openai/v1`,和下面的模型列表不是同一个前缀(2026-12-21 实测:
    /// `/inference/go/v1/chat/completions` 不是文档给的路径)。
    var chatURL: URL {
        switch self {
        case .deepSeek: URL(string: "https://api.deepseek.com/chat/completions")!
        case .openCodeGo: URL(string: "https://opencode.ai/inference/go/openai/v1/chat/completions")!
        }
    }

    var modelsURL: URL {
        switch self {
        case .deepSeek: URL(string: "https://api.deepseek.com/models")!
        case .openCodeGo: URL(string: "https://opencode.ai/inference/go/v1/models")!
        }
    }

    var defaultModel: String {
        switch self {
        case .deepSeek: "deepseek-chat"
        case .openCodeGo: "deepseek-v4.1-flash"
        }
    }

    /// 请求体里要额外带的字段。Go 上的 deepseek 系列默认开思考,对这类短结构化输出只多花 token、
    /// 拖慢响应;Hindsight 部署那边同样关掉了(`thinking: disabled`,输出 token 约为默认的 1/6)。
    func extraBody(model: String) -> [String: Any] {
        switch self {
        case .deepSeek:
            return [:]
        case .openCodeGo:
            return model.hasPrefix("deepseek") ? ["thinking": ["type": "disabled"]] : [:]
        }
    }
}

/// 一次调用要用的全部配置,从设置里取快照(调用期间改设置不影响在途请求)。
struct LLMConfig: Sendable, Equatable {
    var provider: LLMProvider
    var apiKey: String
    var model: String
    /// OpenCode Go 必需的 `x-opencode-session`:同一段对话(一场会议)用同一个,Go 据此路由和做 prompt 缓存。
    /// 缺了它 Go 直接拒绝(`MissingSessionID`)。nil = 每次调用现造一个。
    var sessionID: String?

    var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    var resolvedModel: String {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return m.isEmpty ? provider.defaultModel : m
    }
    var isUsable: Bool { !trimmedKey.isEmpty }

    static func newSessionID() -> String { "ses_ls_" + UUID().uuidString.lowercased() }
}

/// OpenAI 兼容的对话客户端。只做非流式的一问一答。
struct ChatClient: Sendable {
    let config: LLMConfig
    var session: URLSession = .shared

    enum ChatError: Error, Equatable {
        case missingKey
        case http(Int, String)
        case badResponse(String)
    }

    static let userAgent: String = {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return "LiveSubtitle/\(v)"
    }()

    private struct ChatCompletionResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message
        }
        let choices: [Choice]
    }

    private struct ModelsResponse: Decodable {
        struct Model: Decodable { let id: String }
        let data: [Model]
    }

    /// 发一轮 system + user,返回 assistant 的文本。`json = true` 时要求模型只输出一个 JSON 对象。
    func complete(system: String, user: String, json: Bool,
                  temperature: Double = 0.3, timeout: TimeInterval = 30) async throws -> String {
        let request = try makeChatRequest(system: system, user: user, json: json,
                                          temperature: temperature, timeout: timeout)
        let data = try await send(request)
        let completion: ChatCompletionResponse
        do {
            completion = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        } catch {
            throw ChatError.badResponse("顶层响应解析失败: \(String(data: data, encoding: .utf8) ?? "")")
        }
        guard let content = completion.choices.first?.message.content, !content.isEmpty else {
            throw ChatError.badResponse("choices 为空")
        }
        return content
    }

    /// 该 provider 下可用的模型 id。
    func listModels() async throws -> [String] {
        guard config.isUsable else { throw ChatError.missingKey }
        var request = URLRequest(url: config.provider.modelsURL)
        request.timeoutInterval = 15
        applyHeaders(&request)
        let data = try await send(request)
        do {
            return try JSONDecoder().decode(ModelsResponse.self, from: data).data.map(\.id)
        } catch {
            throw ChatError.badResponse("模型列表解析失败")
        }
    }

    /// 拼请求(不发)。非 private:测试据此核对 URL、header 和 body。
    func makeChatRequest(system: String, user: String, json: Bool,
                         temperature: Double, timeout: TimeInterval) throws -> URLRequest {
        guard config.isUsable else { throw ChatError.missingKey }
        let model = config.resolvedModel
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
            "temperature": temperature,
        ]
        if json { body["response_format"] = ["type": "json_object"] }
        for (k, v) in config.provider.extraBody(model: model) { body[k] = v }

        var request = URLRequest(url: config.provider.chatURL)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout   // 避免半开网络下默认 60s 静默挂起
        applyHeaders(&request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func applyHeaders(_ request: inout URLRequest) {
        request.setValue("Bearer \(config.trimmedKey)", forHTTPHeaderField: "Authorization")
        // Go 要求客户端报自己的名字,不要用通用 HTTP 库的 UA
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if config.provider == .openCodeGo {
            request.setValue(config.sessionID ?? LLMConfig.newSessionID(), forHTTPHeaderField: "x-opencode-session")
        }
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ChatError.badResponse("非 HTTP 响应")
        }
        guard http.statusCode == 200 else {
            throw ChatError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    /// 给 UI 的简短失败原因(区分坏 key / 限流 / 网络),不塞 http body 长串。
    static func shortReason(_ error: Error) -> String {
        if let e = error as? ChatError {
            switch e {
            case .missingKey: return "未配置 key"
            case .http(401, _), .http(403, _): return "key 无效或无权限(HTTP 401/403)"
            case .http(429, _): return "被限流(HTTP 429)"
            case .http(let code, _): return "HTTP \(code)"
            case .badResponse: return "响应异常"
            }
        }
        return (error as NSError).localizedDescription   // 网络类(超时/断网等)
    }
}
