import XCTest
@testable import LiveSubtitle

@MainActor
final class AssistantSettingsTests: XCTestCase {
    private func freshSuite() -> UserDefaults { UserDefaults(suiteName: "test.ls.\(UUID().uuidString)")! }

    func testDefaults() {
        let s = SubtitleStore(defaults: freshSuite())
        XCTAssertEqual(s.llmProvider, .deepSeek)          // 老用户升级后行为不变
        XCTAssertEqual(s.deepSeekModel, "")
        XCTAssertEqual(s.openCodeGoAPIKey, "")
        XCTAssertEqual(s.openCodeGoModel, "")
        XCTAssertEqual(s.hindsightURL, "http://127.0.0.1:8888")
        XCTAssertEqual(s.hindsightBank, "coding-agent::main")
        XCTAssertEqual(s.hindsightRecallTags, "")
        XCTAssertTrue(s.hindsightWriteBack)
        XCTAssertEqual(s.hindsightWriteTags, "meeting, source:live-subtitle")
        XCTAssertFalse(s.assistantEnabled)                // 默认关:开了才上云
        XCTAssertEqual(s.meetingTopic, "")
    }

    func testPersistAcrossInstances() {
        let suite = freshSuite()
        let s1 = SubtitleStore(defaults: suite)
        s1.llmProvider = .openCodeGo
        s1.openCodeGoAPIKey = "oc-key"
        s1.openCodeGoModel = "glm-5.3-fast"
        s1.deepSeekModel = "deepseek-reasoner"
        s1.hindsightURL = "http://10.0.0.2:8888"
        s1.hindsightBank = "meetings"
        s1.hindsightRecallTags = "meeting"
        s1.hindsightWriteBack = false
        s1.hindsightWriteTags = "meeting"
        s1.assistantEnabled = true
        s1.meetingTopic = "周会"

        let s2 = SubtitleStore(defaults: suite)
        XCTAssertEqual(s2.llmProvider, .openCodeGo)
        XCTAssertEqual(s2.openCodeGoAPIKey, "oc-key")
        XCTAssertEqual(s2.openCodeGoModel, "glm-5.3-fast")
        XCTAssertEqual(s2.deepSeekModel, "deepseek-reasoner")
        XCTAssertEqual(s2.hindsightURL, "http://10.0.0.2:8888")
        XCTAssertEqual(s2.hindsightBank, "meetings")
        XCTAssertEqual(s2.hindsightRecallTags, "meeting")
        XCTAssertFalse(s2.hindsightWriteBack)
        XCTAssertEqual(s2.hindsightWriteTags, "meeting")
        XCTAssertTrue(s2.assistantEnabled)
        XCTAssertEqual(s2.meetingTopic, "周会")
    }

    func testLLMConfigFollowsProvider() {
        let s = SubtitleStore(defaults: freshSuite())
        s.deepSeekAPIKey = "ds"
        s.openCodeGoAPIKey = "oc"
        s.openCodeGoModel = "glm-5.3-fast"
        XCTAssertEqual(s.llmConfig(sessionID: nil),
                       LLMConfig(provider: .deepSeek, apiKey: "ds", model: "", sessionID: nil))
        XCTAssertEqual(s.llmConfig(sessionID: nil).resolvedModel, "deepseek-chat")
        s.llmProvider = .openCodeGo
        let c = s.llmConfig(sessionID: "ses_ls_1")
        XCTAssertEqual(c, LLMConfig(provider: .openCodeGo, apiKey: "oc", model: "glm-5.3-fast", sessionID: "ses_ls_1"))
    }

    func testParseTags() {
        XCTAssertEqual(SubtitleStore.parseTags(" meeting, source:live-subtitle ，meeting,, "),
                       ["meeting", "source:live-subtitle"])
        XCTAssertEqual(SubtitleStore.parseTags(""), [])
    }
}
