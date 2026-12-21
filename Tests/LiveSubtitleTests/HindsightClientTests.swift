import XCTest
@testable import LiveSubtitle

final class HindsightClientTests: XCTestCase {
    func testBaseURLNormalization() throws {
        XCTAssertEqual(try HindsightClient(baseURL: " 127.0.0.1:8888/ ", bank: "b").baseURL.absoluteString,
                       "http://127.0.0.1:8888")
        XCTAssertEqual(try HindsightClient(baseURL: "https://mem.example.com//", bank: "b").baseURL.absoluteString,
                       "https://mem.example.com")
        XCTAssertThrowsError(try HindsightClient(baseURL: "", bank: "b"))
        XCTAssertThrowsError(try HindsightClient(baseURL: "ftp://x", bank: "b"))
    }

    /// bank id 带 `::`,得作为一个 path 段原样落进 URL。
    func testBankURLKeepsColons() throws {
        let c = try HindsightClient(baseURL: "http://127.0.0.1:8888", bank: " coding-agent::main ")
        let url = try c.bankURL("memories/recall")
        XCTAssertEqual(url.path(percentEncoded: false), "/v1/default/banks/coding-agent::main/memories/recall")
    }

    func testEmptyBankThrows() throws {
        let c = try HindsightClient(baseURL: "http://127.0.0.1:8888", bank: "  ")
        XCTAssertThrowsError(try c.bankURL("memories")) {
            XCTAssertEqual($0 as? HindsightClient.HindsightError, .emptyBank)
        }
    }

    func testRecallRequestAndParse() async throws {
        let (session, token) = StubURLProtocol.session { _, _ in
            (200, StubURLProtocol.json(["results": [
                ["text": "A 决定用 PG", "type": "world", "document_id": "file:/x/docs/a.md", "tags": ["project:x"]],
                ["text": "", "type": "world"],
                ["text": "B", "type": "experience", "context": "会话"],
            ], "trace": NSNull()]))
        }
        let c = try HindsightClient(baseURL: "http://127.0.0.1:8888", bank: "bank1", session: session)
        let memories = try await c.recall(query: "数据库", tags: ["meeting", "project:x"], maxTokens: 900, limit: 5)
        XCTAssertEqual(memories.map(\.text), ["A 决定用 PG", "B"])    // 空文本丢掉
        XCTAssertEqual(memories.first?.documentID, "file:/x/docs/a.md")

        let (req, body) = try XCTUnwrap(StubURLProtocol.requests(token).first)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.path(percentEncoded: false), "/v1/default/banks/bank1/memories/recall")
        let b = body.jsonObject
        XCTAssertEqual(b["query"] as? String, "数据库")
        XCTAssertEqual(b["max_tokens"] as? Int, 900)
        XCTAssertEqual(b["budget"] as? String, "low")
        XCTAssertEqual(b["tags"] as? [String], ["meeting", "project:x"])
        XCTAssertEqual(b["tags_match"] as? String, "any")
    }

    func testRecallWithoutTagsSendsNoTagFilter() async throws {
        let (session, token) = StubURLProtocol.session { _, _ in (200, StubURLProtocol.json(["results": []])) }
        let c = try HindsightClient(baseURL: "http://h:1", bank: "b", session: session)
        _ = try await c.recall(query: "q", tags: [])
        let b = try XCTUnwrap(StubURLProtocol.requests(token).first).1.jsonObject
        XCTAssertNil(b["tags"])
        XCTAssertNil(b["tags_match"])
    }

    func testRetainRequestShape() async throws {
        let (session, token) = StubURLProtocol.session { _, _ in (200, StubURLProtocol.json(["success": true])) }
        let c = try HindsightClient(baseURL: "http://h:1", bank: "b", session: session)
        try await c.retain(content: "纪要", context: "ctx", documentID: "meeting:1", tags: ["meeting"])
        let (req, body) = try XCTUnwrap(StubURLProtocol.requests(token).first)
        XCTAssertEqual(req.url?.path(percentEncoded: false), "/v1/default/banks/b/memories")
        let b = body.jsonObject
        XCTAssertEqual(b["async"] as? Bool, true)
        let item = try XCTUnwrap((b["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["content"] as? String, "纪要")
        XCTAssertEqual(item["context"] as? String, "ctx")
        XCTAssertEqual(item["document_id"] as? String, "meeting:1")
        XCTAssertEqual(item["tags"] as? [String], ["meeting"])
    }

    func testHTTPErrorMapping() async throws {
        let (session, _) = StubURLProtocol.session { _, _ in (404, Data("not found".utf8)) }
        let c = try HindsightClient(baseURL: "http://h:1", bank: "nope", session: session)
        do {
            _ = try await c.recall(query: "q", tags: [])
            XCTFail("应当抛错")
        } catch {
            XCTAssertEqual(error as? HindsightClient.HindsightError, .http(404, "not found"))
            XCTAssertTrue(HindsightClient.shortReason(error).contains("404"))
        }
    }
}
