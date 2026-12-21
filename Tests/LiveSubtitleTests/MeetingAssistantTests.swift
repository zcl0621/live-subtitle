import XCTest
@testable import LiveSubtitle

@MainActor
final class MeetingAssistantTests: XCTestCase {
    private final class Clock { var t = Date(timeIntervalSince1970: 1_797_800_000) }

    private let insightJSON = #"{"summary":["在讨论上线"],"context":[{"text":"上次定了灰度","ref":1}],"suggestions":["问回滚"],"actions":["老王:周五前"]}"#
    private let wrapUpJSON = #"{"title":"上线评审","summary":["定了下周二上线"],"decisions":["下周二上线"],"actions":["老王写回滚方案"]}"#

    /// 按路径分流的桩:recall / chat / retain。chat 第一次问的是会中刷新,含 wrapUp 提示词的是收尾。
    private func makeSession(recallStatus: Int = 200) -> (URLSession, String) {
        let insight = insightJSON, wrapUp = wrapUpJSON
        return StubURLProtocol.session { req, body in
            let path = req.url?.path() ?? ""
            if path.hasSuffix("/memories/recall") {
                return (recallStatus, StubURLProtocol.json(["results": [
                    ["text": "灰度发布先 5%", "type": "world", "document_id": "file:/x/release.md"],
                ]]))
            }
            if path.hasSuffix("/chat/completions") {
                let system = ((body.jsonObject["messages"] as? [[String: String]])?.first?["content"]) ?? ""
                let content = system.contains("会议已经结束") ? wrapUp : insight
                return (200, StubURLProtocol.json(["choices": [["message": ["content": content]]]]))
            }
            if path.hasSuffix("/memories") { return (200, StubURLProtocol.json(["success": true])) }
            return (404, Data())
        }
    }

    private func makeStore(key: String = "sk-test") -> SubtitleStore {
        let s = SubtitleStore(defaults: UserDefaults(suiteName: "test.ls.\(UUID().uuidString)")!)
        s.deepSeekAPIKey = key
        s.meetingTopic = "上线评审"
        s.beginSession(language: .english)   // CaptionEngine.init 会做这一步
        return s
    }

    private func addFinals(_ store: SubtitleStore, _ n: Int) {
        for i in 0..<n { store.commitFinal(track: i.isMultiple(of: 2) ? .system : .mic, text: "sentence \(i)") }
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testRefreshUsesRecallThenLLM() async throws {
        let store = makeStore()
        let (session, token) = makeSession()
        let a = MeetingAssistant(store: store, urlSession: session)
        let clock = Clock()
        a.now = { clock.t }
        a.begin()
        addFinals(store, 4)
        clock.t += 16
        a.tick()
        XCTAssertTrue(a.isRefreshing)
        await waitUntil { !a.isRefreshing }

        XCTAssertEqual(a.insight.summary, ["在讨论上线"])
        XCTAssertEqual(a.insight.context, [.init(text: "上次定了灰度", source: "release.md")])
        XCTAssertEqual(a.memoryCount, 1)
        XCTAssertEqual(a.status, "")
        XCTAssertEqual(a.lastUpdated, clock.t)

        let reqs = StubURLProtocol.requests(token)
        XCTAssertEqual(reqs.map { $0.0.url?.path() ?? "" }.map { ($0 as NSString).lastPathComponent },
                       ["recall", "completions"])
        XCTAssertTrue((reqs[0].1.jsonObject["query"] as? String)?.hasPrefix("上线评审") == true)
        let user = ((reqs[1].1.jsonObject["messages"] as? [[String: String]])?.last?["content"]) ?? ""
        XCTAssertTrue(user.contains("M1. 灰度发布先 5%"))
        XCTAssertTrue(user.contains("对方:sentence 0"))
    }

    func testNoRefreshInsideMinInterval() async throws {
        let store = makeStore()
        let (session, token) = makeSession()
        let a = MeetingAssistant(store: store, urlSession: session)
        let clock = Clock()
        a.now = { clock.t }
        a.begin()
        addFinals(store, 10)
        clock.t += 10
        a.tick()
        XCTAssertFalse(a.isRefreshing)
        XCTAssertTrue(StubURLProtocol.requests(token).isEmpty)
    }

    func testMissingKeyShowsStatusAndSendsNothing() async throws {
        let store = makeStore(key: "")
        let (session, token) = makeSession()
        let a = MeetingAssistant(store: store, urlSession: session)
        a.begin()
        XCTAssertTrue(a.status.contains("未配置 DeepSeek key"))
        addFinals(store, 4)
        a.refreshNow()
        XCTAssertFalse(a.isRefreshing)
        XCTAssertTrue(StubURLProtocol.requests(token).isEmpty)
    }

    /// Hindsight 挂了不该连累助手:照样出结果,只是在状态里说本轮没带记忆。
    func testHindsightFailureStillProducesInsight() async throws {
        let store = makeStore()
        let (session, _) = makeSession(recallStatus: 500)
        let a = MeetingAssistant(store: store, urlSession: session)
        a.begin()
        addFinals(store, 2)
        a.refreshNow()
        await waitUntil { !a.isRefreshing }
        XCTAssertEqual(a.insight.summary, ["在讨论上线"])
        XCTAssertEqual(a.insight.context.first?.source, nil)   // 没有记忆就没有来源
        XCTAssertNil(a.memoryCount)
        XCTAssertTrue(a.status.contains("Hindsight 不可用"))
    }

    func testFinishWritesBackWrapUp() async throws {
        let store = makeStore()
        let (session, token) = makeSession()
        let a = MeetingAssistant(store: store, urlSession: session)
        a.begin()
        addFinals(store, AssistantPolicy.minFinalsForWriteBack)
        a.finish(writeBack: true)
        XCTAssertFalse(a.isActive)
        await waitUntil { a.writeBackStatus.hasPrefix("已写回") }
        XCTAssertEqual(a.writeBackStatus, "已写回 Hindsight:上线评审")

        let retain = try XCTUnwrap(StubURLProtocol.requests(token).first { $0.0.url?.path().hasSuffix("/memories") == true })
        XCTAssertEqual(retain.0.url?.path(percentEncoded: false), "/v1/default/banks/coding-agent::main/memories")
        let item = try XCTUnwrap((retain.1.jsonObject["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["document_id"] as? String, "meeting:\(store.sessionID.uuidString.lowercased())")
        XCTAssertEqual(item["tags"] as? [String], ["meeting", "source:live-subtitle"])
        let content = try XCTUnwrap(item["content"] as? String)
        XCTAssertTrue(content.contains("# 会议纪要:上线评审"))
        XCTAssertTrue(content.contains("## 待办\n- 老王写回滚方案"))
    }

    func testFinishSkipsShortMeetingsAndRespectsSetting() async throws {
        let store = makeStore()
        let (session, token) = makeSession()
        let a = MeetingAssistant(store: store, urlSession: session)
        a.begin()
        addFinals(store, 2)
        a.finish(writeBack: true)
        XCTAssertEqual(a.writeBackStatus, "本场只有 2 句,未写回 Hindsight")

        store.hindsightWriteBack = false
        a.begin()
        addFinals(store, 10)
        a.finish(writeBack: true)
        XCTAssertEqual(a.writeBackStatus, "")
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(StubURLProtocol.requests(token).isEmpty)
    }

    /// 审查发现的问题:会中清空字幕后,行数差变负,自动刷新停摆,旧总结还会被继续喂给模型。
    func testClearMidMeetingDropsInsightAndKeepsAutoRefreshWorking() async throws {
        let store = makeStore()
        let (session, token) = makeSession()
        let a = MeetingAssistant(store: store, urlSession: session)
        let clock = Clock()
        a.now = { clock.t }
        a.begin()
        addFinals(store, 8)
        clock.t += 16
        a.tick()
        await waitUntil { !a.isRefreshing }
        XCTAssertFalse(a.insight.isEmpty)

        store.clearAll()
        a.tick()
        XCTAssertTrue(a.insight.isEmpty)            // 旧总结随字幕一起丢
        addFinals(store, 4)
        clock.t += 16
        a.tick()
        XCTAssertTrue(a.isRefreshing)                // 清空后攒够 4 句照样自动刷新
        await waitUntil { !a.isRefreshing }
        let lastChat = try XCTUnwrap(StubURLProtocol.requests(token).last { $0.0.url?.path().hasSuffix("/chat/completions") == true })
        let user = ((lastChat.1.jsonObject["messages"] as? [[String: String]])?.last?["content"]) ?? ""
        XCTAssertFalse(user.contains("# 上一轮总结"))  // 清空前的总结不再当作上一轮喂回去
        XCTAssertFalse(user.contains("sentence 7"))   // 清空前的字幕也不在窗口里
    }

    /// 审查发现的问题:单场超过 2000 行开始截断后,本场终句数不再增长,自动刷新永远不触发。
    func testAutoRefreshStillFiresAfterLineTrim() async throws {
        let store = makeStore()
        let (session, _) = makeSession()
        let a = MeetingAssistant(store: store, urlSession: session)
        let clock = Clock()
        a.now = { clock.t }
        a.begin()
        addFinals(store, 2001)
        clock.t += 16
        a.tick()
        await waitUntil { !a.isRefreshing }
        let before = store.visibleLines.count
        addFinals(store, 4)
        XCTAssertEqual(store.visibleLines.count, before)   // 已在上限,行数不再增长
        clock.t += 16
        a.tick()
        XCTAssertTrue(a.isRefreshing)
        await waitUntil { !a.isRefreshing }
    }
}
