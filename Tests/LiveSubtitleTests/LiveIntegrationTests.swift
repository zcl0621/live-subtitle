import XCTest
@testable import LiveSubtitle

/// 真连外部服务的冒烟测试,默认跳过。手动跑:
///   LS_LIVE_TESTS=1 swift test --filter LiveIntegrationTests
/// Hindsight 地址取 LS_HINDSIGHT_URL(默认本机 8888),bank 取 LS_HINDSIGHT_BANK(默认 coding-agent::main);
/// OpenCode Go key 取 LS_OPENCODE_KEY,没有就读 ~/.claude/keys/opencode.key;
/// DeepSeek key 取 LS_DEEPSEEK_KEY,没有就读 ~/.claude/keys/deepseek.key。
/// 只读:recall + 一次对话,不往 Hindsight 写东西。
final class LiveIntegrationTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    override func setUpWithError() throws {
        try XCTSkipUnless(env["LS_LIVE_TESTS"] == "1", "设 LS_LIVE_TESTS=1 才跑真连测试")
    }

    private func hindsight() throws -> HindsightClient {
        try HindsightClient(baseURL: env["LS_HINDSIGHT_URL"] ?? SubtitleStore.defaultHindsightURL,
                            bank: env["LS_HINDSIGHT_BANK"] ?? SubtitleStore.defaultHindsightBank)
    }

    private func key(env name: String, file: String) throws -> String {
        if let k = env[name], !k.isEmpty { return k }
        let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/keys/\(file)")
        let k = (try? String(contentsOf: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try XCTSkipIf(k.isEmpty, "没有 \(name)")
        return k
    }

    func testHindsightHealthBanksAndRecall() async throws {
        let c = try hindsight()
        try await c.health()
        let banks = try await c.listBanks()
        XCTAssertTrue(banks.contains(c.bank), "bank 列表:\(banks)")
        let memories = try await c.recall(query: "会议 字幕 翻译", tags: [])
        XCTAssertFalse(memories.isEmpty)
        print("recall 命中 \(memories.count) 条,首条:\(memories[0].text.prefix(60))")
    }

    /// 端到端走一遍助手的一轮:真 recall + 真大模型调用 + 解析成四块。
    func testAssistantRoundTripOnOpenCodeGo() async throws {
        try await roundTrip(LLMConfig(provider: .openCodeGo, apiKey: try key(env: "LS_OPENCODE_KEY", file: "opencode.key"),
                                      model: "", sessionID: LLMConfig.newSessionID()))
    }

    func testAssistantRoundTripOnDeepSeek() async throws {
        try await roundTrip(LLMConfig(provider: .deepSeek, apiKey: try key(env: "LS_DEEPSEEK_KEY", file: "deepseek.key"),
                                      model: env["LS_DEEPSEEK_MODEL"] ?? "", sessionID: nil))
    }

    private func roundTrip(_ config: LLMConfig) async throws {
        let memories = try await hindsight().recall(query: "LiveSubtitle 翻译语言包", tags: [])
        let transcript = """
        对方:We should ship the subtitle translation this Friday.(译:我们应该这周五发布字幕翻译。)
        我:But users still need to install the Chinese language pack manually.(译:但用户仍需手动安装中文语言包。)
        对方:Then let's add a hint in the control panel, and Lao Wang will write it.(译:那就在控制面板加个提示,老王来写。)
        """
        let user = AssistantPolicy.userPrompt(topic: "字幕翻译发布", previous: nil, memories: memories,
                                              transcriptWindow: transcript)
        let started = Date()
        let content = try await ChatClient(config: config)
            .complete(system: AssistantPolicy.systemPrompt, user: user, json: true)
        print(String(format: "%@ / %@ 耗时 %.1fs,记忆 %d 条", config.provider.displayName, config.resolvedModel,
                     Date().timeIntervalSince(started), memories.count))
        let insight = try AssistantPolicy.parseInsight(content, memories: memories)
        print("summary:", insight.summary)
        print("context:", insight.context.map { "\($0.text) [\($0.source ?? "-")]" })
        print("suggestions:", insight.suggestions)
        print("actions:", insight.actions)
        XCTAssertFalse(insight.summary.isEmpty)
        XCTAssertFalse(insight.actions.isEmpty)
    }
}
