import XCTest
@testable import LiveSubtitle

final class ChatClientTests: XCTestCase {
    private func body(_ r: URLRequest) -> [String: Any] { (r.httpBody ?? Data()).jsonObject }

    func testDeepSeekRequestShape() throws {
        let client = ChatClient(config: LLMConfig(provider: .deepSeek, apiKey: " sk-1 ", model: "", sessionID: nil))
        let r = try client.makeChatRequest(system: "S", user: "U", json: true, temperature: 0.3, timeout: 30)
        XCTAssertEqual(r.url?.absoluteString, "https://api.deepseek.com/chat/completions")
        XCTAssertEqual(r.httpMethod, "POST")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer sk-1")   // key 去空白
        XCTAssertNil(r.value(forHTTPHeaderField: "x-opencode-session"))
        let b = body(r)
        XCTAssertEqual(b["model"] as? String, "deepseek-chat")                         // 空模型名 → 默认模型
        XCTAssertEqual((b["response_format"] as? [String: String])?["type"], "json_object")
        XCTAssertNil(b["thinking"])
        let messages = b["messages"] as? [[String: String]]
        XCTAssertEqual(messages?.map { $0["role"] }, ["system", "user"])
        XCTAssertEqual(messages?.map { $0["content"] }, ["S", "U"])
    }

    func testOpenCodeGoRequestShape() throws {
        let client = ChatClient(config: LLMConfig(provider: .openCodeGo, apiKey: "oc", model: "deepseek-v4.1-flash",
                                                  sessionID: "ses_ls_abc"))
        let r = try client.makeChatRequest(system: "S", user: "U", json: false, temperature: 0.3, timeout: 30)
        XCTAssertEqual(r.url?.absoluteString, "https://opencode.ai/inference/go/openai/v1/chat/completions")
        XCTAssertEqual(r.value(forHTTPHeaderField: "x-opencode-session"), "ses_ls_abc")
        XCTAssertTrue(r.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("LiveSubtitle/") == true)
        let b = body(r)
        XCTAssertEqual((b["thinking"] as? [String: String])?["type"], "disabled")
        XCTAssertNil(b["response_format"])
    }

    /// 没给会话 id 也要带一个 —— Go 缺了这个头直接拒绝。
    func testOpenCodeGoAlwaysSendsSessionHeader() throws {
        let client = ChatClient(config: LLMConfig(provider: .openCodeGo, apiKey: "oc", model: "glm-5.3-fast", sessionID: nil))
        let r = try client.makeChatRequest(system: "S", user: "U", json: true, temperature: 0.3, timeout: 30)
        XCTAssertTrue(r.value(forHTTPHeaderField: "x-opencode-session")?.hasPrefix("ses_ls_") == true)
        XCTAssertNil(body(r)["thinking"])   // 非 deepseek 模型不带 thinking 字段
    }

    func testMissingKeyThrows() {
        let client = ChatClient(config: LLMConfig(provider: .deepSeek, apiKey: "  ", model: "", sessionID: nil))
        XCTAssertThrowsError(try client.makeChatRequest(system: "", user: "", json: true, temperature: 0, timeout: 1)) {
            XCTAssertEqual($0 as? ChatClient.ChatError, .missingKey)
        }
    }

    func testCompleteReturnsContent() async throws {
        let (session, _) = StubURLProtocol.session { _, _ in
            (200, StubURLProtocol.json(["choices": [["message": ["role": "assistant", "content": "{\"ok\":true}"]]]]))
        }
        let client = ChatClient(config: LLMConfig(provider: .deepSeek, apiKey: "k", model: "", sessionID: nil), session: session)
        let content = try await client.complete(system: "s", user: "u", json: true)
        XCTAssertEqual(content, "{\"ok\":true}")
    }

    func testHTTPErrorMapping() async {
        let (session, _) = StubURLProtocol.session { _, _ in (401, Data("bad key".utf8)) }
        let client = ChatClient(config: LLMConfig(provider: .openCodeGo, apiKey: "k", model: "", sessionID: nil), session: session)
        do {
            _ = try await client.complete(system: "s", user: "u", json: true)
            XCTFail("应当抛错")
        } catch {
            XCTAssertEqual(error as? ChatClient.ChatError, .http(401, "bad key"))
            XCTAssertTrue(ChatClient.shortReason(error).contains("401"))
        }
    }

    func testListModelsUsesModelsURL() async throws {
        let (session, token) = StubURLProtocol.session { _, _ in
            (200, StubURLProtocol.json(["data": [["id": "deepseek-v4.1-flash"], ["id": "glm-5.3-fast"]]]))
        }
        let client = ChatClient(config: LLMConfig(provider: .openCodeGo, apiKey: "k", model: "", sessionID: nil), session: session)
        let models = try await client.listModels()
        XCTAssertEqual(models, ["deepseek-v4.1-flash", "glm-5.3-fast"])
        XCTAssertEqual(StubURLProtocol.requests(token).first?.0.url?.absoluteString,
                       "https://opencode.ai/inference/go/v1/models")
    }
}
