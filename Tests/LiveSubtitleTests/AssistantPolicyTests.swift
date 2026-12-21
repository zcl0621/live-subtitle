import XCTest
@testable import LiveSubtitle

final class AssistantPolicyTests: XCTestCase {
    private typealias P = AssistantPolicy
    private func mem(_ text: String, doc: String? = nil, ctx: String? = nil) -> HindsightClient.Memory {
        HindsightClient.Memory(text: text, type: "world", context: ctx, tags: nil, documentID: doc)
    }

    // MARK: - 刷新判定

    func testShouldRefresh() {
        XCTAssertFalse(P.shouldRefresh(newFinals: 0, sinceLast: 999, inFlight: false))   // 没新内容不刷
        XCTAssertFalse(P.shouldRefresh(newFinals: 10, sinceLast: 999, inFlight: true))   // 在途不叠
        XCTAssertFalse(P.shouldRefresh(newFinals: 10, sinceLast: 14.9, inFlight: false)) // 最短间隔内不刷
        XCTAssertTrue(P.shouldRefresh(newFinals: 4, sinceLast: 15, inFlight: false))     // 攒够句数
        XCTAssertFalse(P.shouldRefresh(newFinals: 3, sinceLast: 29.9, inFlight: false))  // 句数不够、时间也不够
        XCTAssertTrue(P.shouldRefresh(newFinals: 1, sinceLast: 30, inFlight: false))     // 句数不够但够久了
    }

    // MARK: - 输入拼接

    func testTranscriptLinesUsesFinalsRenamesAndSkipsProvisional() {
        let lines = [
            SubtitleLine(speaker: SpeakerID(track: .system, kind: .cluster(1)), original: "Hello", translated: "你好", isFinal: true),
            SubtitleLine(speaker: .unresolved(.mic), original: "half", isFinal: false),
            SubtitleLine(speaker: .unresolved(.mic), original: "OK then", translated: "那么好",
                         isFinal: true, translationProvisional: true),
        ]
        let rows = P.transcriptLines(lines, speakerNames: [.cluster(1): "老王"])
        XCTAssertEqual(rows, ["老王:Hello(译:你好)", "我:OK then"])
    }

    func testTailKeepsNewestWithinBudget() {
        XCTAssertEqual(P.tail(["aaaa", "bbbb", "cccc"], maxChars: 9), "bbbb\ncccc")
        XCTAssertEqual(P.tail(["aaaa", "bbbb", "cccc"], maxChars: 8), "cccc")
        XCTAssertEqual(P.tail(["0123456789"], maxChars: 4), "6789")   // 单行超长截尾部
        XCTAssertEqual(P.tail([], maxChars: 10), "")
    }

    func testRecallQueryIncludesTopicAndIsCapped() {
        let long = Array(repeating: String(repeating: "x", count: 100), count: 10)
        let q = P.recallQuery(topic: "  数据迁移评审 ", recentOriginals: long)
        XCTAssertTrue(q.hasPrefix("数据迁移评审\n"))
        XCTAssertLessThanOrEqual(q.count, P.queryChars)
        XCTAssertEqual(P.recallQuery(topic: "", recentOriginals: ["a", "b"]), "a b")
    }

    func testUserPromptNumbersMemories() {
        let prompt = P.userPrompt(topic: "", previous: nil, memories: [mem("甲"), mem("乙")], transcriptWindow: "我:hi")
        XCTAssertTrue(prompt.contains("M1. 甲\nM2. 乙"))
        XCTAssertTrue(prompt.contains("# 最近字幕\n我:hi"))
        XCTAssertTrue(prompt.contains("(未填)"))
    }

    func testSourceLabel() {
        XCTAssertEqual(P.sourceLabel(mem("t", doc: "file:/Users/z/Project/x/docs/architecture.md")), "architecture.md")
        XCTAssertEqual(P.sourceLabel(mem("t", doc: "meeting:abc")), "过往会议")
        XCTAssertEqual(P.sourceLabel(mem("t", doc: "conversation:542a477c")), "过往对话")
        XCTAssertEqual(P.sourceLabel(mem("t", doc: "claude-session:542a477c-fe17")), "过往对话")
        XCTAssertEqual(P.sourceLabel(mem("t", doc: "commit:5eb2a44")), "commit:5eb2a44")
        XCTAssertEqual(P.sourceLabel(mem("t", ctx: "会话")), "会话")
        XCTAssertEqual(P.sourceLabel(mem("t")), "world")
    }

    // MARK: - 解析

    func testParseInsightFull() throws {
        let content = """
        ```json
        {"summary":["讨论迁移"," "],"context":[{"text":"上次定了用 PG","ref":2},{"text":"无出处","ref":9}],
         "suggestions":["问回滚方案"],"actions":["老王:周五前给方案"]}
        ```
        """
        let i = try P.parseInsight(content, memories: [mem("a"), mem("b", doc: "file:/x/plan.md")])
        XCTAssertEqual(i.summary, ["讨论迁移"])        // 空白条目丢掉
        XCTAssertEqual(i.context, [.init(text: "上次定了用 PG", source: "plan.md"),
                                   .init(text: "无出处", source: nil)])   // 越界 ref 不崩、无来源
        XCTAssertEqual(i.suggestions, ["问回滚方案"])
        XCTAssertEqual(i.actions, ["老王:周五前给方案"])
    }

    /// 模型少给字段、ref 写成字符串、没有记忆时给了 ref —— 都不该让整轮作废或崩溃。
    func testParseInsightTolerant() throws {
        let i = try P.parseInsight(#"{"summary":"只有一条","context":[{"text":"x","ref":"M1"},"纯文本背景"]}"#,
                                   memories: [])
        XCTAssertEqual(i.summary, ["只有一条"])
        XCTAssertEqual(i.context, [.init(text: "x", source: nil), .init(text: "纯文本背景", source: nil)])
        XCTAssertEqual(i.suggestions, [])
        XCTAssertEqual(i.actions, [])

        let j = try P.parseInsight(#"{"context":[{"text":"x","ref":"M1"}]}"#, memories: [mem("a", ctx: "c")])
        XCTAssertEqual(j.context.first?.source, "c")
    }

    func testParseInsightRejectsNonJSON() {
        XCTAssertThrowsError(try P.parseInsight("抱歉,我无法回答", memories: []))
        XCTAssertThrowsError(try P.parseInsight("[1,2]", memories: []))
    }

    func testParseWrapUpAndDocument() throws {
        let w = try P.parseWrapUp(#"{"summary":["定了上线时间"],"decisions":["下周二上线"],"actions":[]}"#)
        XCTAssertEqual(w.title, "会议纪要")   // 缺标题给默认值
        let date = Date(timeIntervalSince1970: 1_797_800_000)
        let doc = P.wrapUpDocument(w, topic: "发布评审", date: date, participants: ["我", "老王"])
        XCTAssertTrue(doc.hasPrefix("# 会议纪要:会议纪要"))
        XCTAssertTrue(doc.contains("议题:发布评审"))
        XCTAssertTrue(doc.contains("发言人(字幕里的标签):我、老王"))
        XCTAssertTrue(doc.contains("## 要点\n- 定了上线时间"))
        XCTAssertTrue(doc.contains("## 决定\n- 下周二上线"))
        XCTAssertFalse(doc.contains("## 待办"))   // 空块不写
        XCTAssertTrue(doc.contains("时间:20"))     // 绝对时间
    }
}
