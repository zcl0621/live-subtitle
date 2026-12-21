import XCTest
@testable import LiveSubtitle

/// 不经过音频和界面,用一段写好的会议字幕把会议助手完整走一遍:
/// 多轮自动刷新(真 Hindsight recall + 真大模型)→ 停止 → 写回 Hindsight → 查回来确认。
///
///   LS_E2E=1 swift test --filter LiveMeetingE2ETests
///
/// 会往 Hindsight **写数据**,所以单独一个开关。会中 recall 用 LS_HINDSIGHT_BANK(默认 coding-agent::main,
/// 要真实记忆才看得出「相关背景」的效果);写回改到 LS_E2E_WRITE_BANK(默认 livesubtitle-e2e),不碰正式 bank。
/// 大模型用 LS_E2E_PROVIDER(deepSeek / openCodeGo,默认 deepSeek),key 读 ~/.claude/keys/ 下的文件。
@MainActor
final class LiveMeetingE2ETests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }
    private var report = ""

    /// 报告同时打印和写文件(LS_E2E_REPORT):swift test 转发子进程 stdout 时会丢掉前面一截。
    private func log(_ items: Any...) {
        let line = items.map { "\($0)" }.joined(separator: " ")
        print(line)
        report += line + "\n"
        if let path = env["LS_E2E_REPORT"] {
            try? report.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    /// (轨, 说话人簇号, 英文原文, 中文译文)。簇号 nil = 「我」。
    private let script: [(Track, Int?, String, String)] = [
        (.system, 0, "Okay, let's start. Today we need to decide where the meeting notes from LiveSubtitle should go.",
         "好,开始吧。今天要定 LiveSubtitle 的会议纪要放哪里。"),
        (.mic, nil, "I'd like to push them into Hindsight, the same memory server we run locally for the coding agent.",
         "我想把它们放进 Hindsight,就是我们本地给编程 agent 用的那个记忆服务。"),
        (.system, 0, "Is that server stable enough? Last month the consolidation queue had tens of thousands of items.",
         "那个服务够稳吗?上个月整合队列积压了好几万条。"),
        (.mic, nil, "Consolidation now runs on OpenCode Go, and it processed about five hundred items in five minutes with zero failures.",
         "整合现在走 OpenCode Go,五分钟处理了大约五百条,零失败。"),
        (.system, 1, "What about cost? Extraction still goes through DeepSeek directly, right?",
         "成本呢?抽取还是直连 DeepSeek 吧?"),
        (.mic, nil, "Yes, extraction and reflect still use DeepSeek. We turned thinking off, which cut output tokens a lot.",
         "对,抽取和 reflect 还走 DeepSeek。我们关掉了思考,输出 token 少了很多。"),
        (.system, 1, "Then I'm worried meeting notes will get mixed with coding memories in the same bank.",
         "那我担心会议纪要会和编程记忆混在同一个 bank 里。"),
        (.system, 0, "Can we tag them? The coding agent recalls by project tags anyway.",
         "能不能打标签?反正编程 agent 是按项目标签 recall 的。"),
        (.mic, nil, "Right, notes get a meeting tag, so project recalls won't pick them up.",
         "对,纪要打 meeting 标签,按项目 recall 时就不会捞到。"),
        (.system, 1, "Okay. Decision: we write notes to Hindsight with the meeting tag, starting this week.",
         "好。决定:纪要写进 Hindsight,打 meeting 标签,本周开始。"),
        (.system, 0, "Action items: Zhang will test it end to end today, and I'll review the summaries on Friday.",
         "待办:小张今天做端到端测试,我周五看一下纪要质量。"),
        (.mic, nil, "One more thing, if OpenCode Go starts rate limiting us, we fall back to DeepSeek.",
         "还有一点,如果 OpenCode Go 开始限流,我们就切回 DeepSeek。"),
        (.system, 1, "Agreed. Let's also keep the assistant off by default because it sends transcripts to the cloud.",
         "同意。助手默认关着,因为它会把字幕发到云端。"),
    ]

    private func key(_ file: String) throws -> String {
        let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/keys/\(file)")
        let k = (try? String(contentsOf: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try XCTSkipIf(k.isEmpty, "~/.claude/keys/\(file) 不存在或为空")
        return k
    }

    private func waitUntil(_ timeout: TimeInterval, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond(), Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func dump(_ title: String, _ i: AssistantInsight, _ a: MeetingAssistant) {
        log("\n===== \(title) | 状态:\(a.status.isEmpty ? "正常" : a.status) | 记忆:\(a.memoryCount.map(String.init) ?? "-") 条")
        log("【总结】"); i.summary.forEach { log("  - \($0)") }
        log("【相关背景】"); i.context.forEach { log("  - \($0.text)  [来源:\($0.source ?? "-")]") }
        log("【建议】"); i.suggestions.forEach { log("  - \($0)") }
        log("【决定和待办】"); i.actions.forEach { log("  - \($0)") }
    }

    func testFullMeetingRound() async throws {
        try XCTSkipUnless(env["LS_E2E"] == "1", "设 LS_E2E=1 才跑(会往 Hindsight 写数据)")
        let store = SubtitleStore(defaults: UserDefaults(suiteName: "test.ls.e2e.\(UUID().uuidString)")!)
        let provider = LLMProvider(rawValue: env["LS_E2E_PROVIDER"] ?? "") ?? .deepSeek
        store.llmProvider = provider
        switch provider {
        case .deepSeek: store.deepSeekAPIKey = try key("deepseek.key")
        case .openCodeGo: store.openCodeGoAPIKey = try key("opencode.key")
        }
        store.hindsightBank = env["LS_HINDSIGHT_BANK"] ?? SubtitleStore.defaultHindsightBank
        store.meetingTopic = "会议纪要写进 Hindsight 的方案"
        store.beginSession(language: .english)

        let assistant = MeetingAssistant(store: store)
        var clock = Date()
        assistant.now = { clock }
        assistant.begin()
        log("provider = \(provider.displayName) / \(store.llmConfig(sessionID: nil).resolvedModel),recall bank = \(store.hindsightBank)")

        // 每句之间时钟走 6 秒,模拟真实语速;tick 由测试驱动,刷新按 AssistantPolicy 的节奏自己触发
        var round = 0
        for (track, cluster, en, zh) in script {
            let id = store.commitFinal(track: track, text: en)
            store.attachTranslation(id: id, zh: zh)
            store.attachSpeaker(id: id, speaker: SpeakerID(track: track, kind: cluster.map { .cluster($0) } ?? .me))
            // 改名要在本场第一句定稿之后:第一条终句会清掉「上一场」的改名(SubtitleStore.renamesPendingExpiry),
            // 真实使用里说话人也是先出现才能被点名改
            if store.speakerNames.isEmpty {
                store.rename(SpeakerID(track: .system, kind: .cluster(0)), to: "老王")
                store.rename(SpeakerID(track: .system, kind: .cluster(1)), to: "Lisa")
            }
            clock += 6
            assistant.tick()
            if assistant.isRefreshing {
                round += 1
                let started = Date()
                await waitUntil(60) { !assistant.isRefreshing }
                log(String(format: "\n(第 %d 轮刷新,发生在第 %d 句后,耗时 %.1fs)", round,
                             store.visibleLines.count, Date().timeIntervalSince(started)))
                dump("第 \(round) 轮", assistant.insight, assistant)
                XCTAssertTrue(assistant.status.isEmpty, assistant.status)
            }
        }
        XCTAssertGreaterThanOrEqual(round, 2, "13 句、每句 6 秒,至少该自动刷新两轮")
        XCTAssertFalse(assistant.insight.summary.isEmpty)

        // 写回改到测试 bank:startWriteBack 在 finish 那一刻读 store 的设置
        let writeBank = env["LS_E2E_WRITE_BANK"] ?? "livesubtitle-e2e"
        store.hindsightBank = writeBank
        let documentID = "meeting:\(store.sessionID.uuidString.lowercased())"
        let started = Date()
        assistant.finish(writeBack: true)
        await waitUntil(150) { !assistant.writeBackStatus.hasPrefix("正在") }
        log(String(format: "\n===== 写回(%.1fs):%@", Date().timeIntervalSince(started), assistant.writeBackStatus))
        XCTAssertTrue(assistant.writeBackStatus.hasPrefix("已写回"), assistant.writeBackStatus)

        // 查回来:文档在不在、正文是什么;再等 Hindsight 后台抽完事实,用 recall 查一次
        let hs = try HindsightClient(baseURL: store.hindsightURL, bank: writeBank)
        let docURL = try hs.bankURL("documents").appending(component: documentID)
        var doc: [String: Any] = [:]
        for _ in 0..<30 {
            if let (data, resp) = try? await URLSession.shared.data(from: docURL),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                break
            }
            try await Task.sleep(for: .seconds(2))
        }
        XCTAssertFalse(doc.isEmpty, "bank \(writeBank) 里查不到文档 \(documentID)")
        log("\n===== Hindsight 里的文档 \(documentID)(bank \(writeBank))")
        log("字段:", doc.keys.sorted())
        if let text = doc["original_text"] as? String ?? doc["text"] as? String ?? doc["content"] as? String {
            log(text)
        }

        var facts: [HindsightClient.Memory] = []
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 120 {
            facts = (try? await hs.recall(query: "会议纪要 Hindsight meeting 标签 决定", tags: [])) ?? []
            if !facts.isEmpty { break }
            try await Task.sleep(for: .seconds(5))
        }
        log(String(format: "\n===== 抽取后 recall(等了 %.0fs):%d 条", Date().timeIntervalSince(t0), facts.count))
        facts.prefix(8).forEach { log("  - [\($0.type ?? "-")] \($0.text.prefix(120))  tags=\($0.tags ?? [])") }
        XCTAssertFalse(facts.isEmpty, "写回后 120 秒内 recall 不到抽取出的事实")
    }
}
