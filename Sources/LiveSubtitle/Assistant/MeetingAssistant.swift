import Foundation
import Observation

/// 会议助手:开会时按节奏把最近字幕 + Hindsight 记忆送给大模型,得到滚动总结 / 相关背景 / 建议 / 待办;
/// 停止时把本场纪要写回 Hindsight。只读 store,不改字幕。
///
/// 生命周期跟一场字幕走:`begin()` 在 CaptionEngine 开场之后调(要用它盖好的 sessionID),
/// `finish(writeBack:)` 在停止时调。中途关掉助手开关也走 `finish(writeBack: false)`。
@MainActor
@Observable
final class MeetingAssistant {
    private(set) var insight = AssistantInsight()
    private(set) var isActive = false
    private(set) var isRefreshing = false
    private(set) var lastUpdated: Date?
    /// 助手窗顶部的状态/错误;空 = 一切正常。
    private(set) var status = ""
    /// 上一轮用到了几条记忆(nil = 没查或没查成)。
    private(set) var memoryCount: Int?
    /// 写回 Hindsight 的进度和结果,显示在控制面板。
    private(set) var writeBackStatus = ""

    @ObservationIgnored private let store: SubtitleStore
    @ObservationIgnored private let urlSession: URLSession
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var sessionID: UUID?
    /// OpenCode Go 的会话头:一场会议一个,Go 据此做 prompt 缓存。
    @ObservationIgnored private var llmSessionID: String?
    /// 上次刷新时 `store.finalsCommitted` 的值;新终句数 = 现在的值 - 它。
    /// 不用本场行数差:清空字幕和超 2000 行截断都会让行数变小,差值变负,自动刷新就停了。
    @ObservationIgnored private var processedFinals = 0
    /// 上次看到的 `store.clearCount`。变了 = 用户清空了字幕,基于旧内容的总结也得丢。
    @ObservationIgnored private var seenClearCount = 0
    /// 写回的序号。后一场的写回(或「太短不写回」)会顶掉前一场还没回来的结果,
    /// 免得 A 场 90 秒后才回来的「已写回」盖掉 B 场的状态。
    @ObservationIgnored private var writeBackSeq = 0
    @ObservationIgnored private var writeBackInFlight = false
    @ObservationIgnored private var lastRefreshAt = Date()
    /// 开场时刻,写进纪要的「时间」。
    @ObservationIgnored private var startedAt = Date()
    /// 代次:begin/finish 时自增,让上一场还在途的刷新结果作废,不糊到新一场的窗上。
    @ObservationIgnored private var generation = 0

    init(store: SubtitleStore, urlSession: URLSession = .shared) {
        self.store = store
        self.urlSession = urlSession
    }

    // MARK: - 生命周期

    func begin() {
        generation &+= 1
        loop?.cancel()
        isActive = true
        isRefreshing = false
        insight = AssistantInsight()
        lastUpdated = nil
        memoryCount = nil
        status = store.llmConfig(sessionID: nil).isUsable ? "" : missingKeyMessage
        sessionID = store.sessionID
        llmSessionID = LLMConfig.newSessionID()
        processedFinals = store.finalsCommitted
        seenClearCount = store.clearCount
        lastRefreshAt = now()
        startedAt = lastRefreshAt
        // 上一场的写回还在跑就留着它的进度提示,跑完它会自己更新
        if !writeBackInFlight { writeBackStatus = "" }
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                self?.tick()
            }
        }
    }

    /// 停止助手。`writeBack = true` 且设置里开了写回、本场够长时,后台生成纪要写进 Hindsight。
    func finish(writeBack: Bool) {
        guard isActive else { return }
        syncClear()
        generation &+= 1
        loop?.cancel(); loop = nil
        isActive = false
        isRefreshing = false
        guard writeBack, store.hindsightWriteBack else { return }
        let finals = sessionFinals()
        guard finals.count >= AssistantPolicy.minFinalsForWriteBack else {
            writeBackSeq &+= 1          // 顶掉上一场还在途的写回结果
            writeBackInFlight = false
            writeBackStatus = "本场只有 \(finals.count) 句,未写回 Hindsight"
            return
        }
        startWriteBack(finals: finals)
    }

    /// 手动刷新:不受最短间隔限制,但在途时不叠加。
    func refreshNow() {
        guard isActive else { return }
        syncClear()
        guard !isRefreshing else { return }
        refresh()
    }

    // MARK: - 刷新

    /// 非 private:测试直接驱动它,不必等 2 秒的循环。
    func tick() {
        guard isActive else { return }
        syncClear()
        let newFinals = store.finalsCommitted - processedFinals
        let since = now().timeIntervalSince(lastRefreshAt)
        if AssistantPolicy.shouldRefresh(newFinals: newFinals, sinceLast: since, inFlight: isRefreshing) {
            refresh()
        }
    }

    private func refresh() {
        let config = store.llmConfig(sessionID: llmSessionID)
        guard config.isUsable else { status = missingKeyMessage; return }
        let finals = sessionFinals()
        processedFinals = store.finalsCommitted
        lastRefreshAt = now()
        guard !finals.isEmpty else { status = "还没有定稿的字幕"; return }

        let rows = AssistantPolicy.transcriptLines(finals, speakerNames: store.speakerNames)
        let window = AssistantPolicy.tail(rows, maxChars: AssistantPolicy.windowChars)
        let topic = store.meetingTopic
        let query = AssistantPolicy.recallQuery(topic: topic,
                                                recentOriginals: finals.suffix(6).map(\.original))
        let hindsight = try? HindsightClient(baseURL: store.hindsightURL, bank: store.hindsightBank,
                                             session: urlSession)
        let tags = SubtitleStore.parseTags(store.hindsightRecallTags)
        let previous = insight
        let gen = generation
        isRefreshing = true

        Task { @MainActor in
            var memories: [HindsightClient.Memory] = []
            var note = ""
            if let hindsight {
                do { memories = try await hindsight.recall(query: query, tags: tags) }
                catch { note = "Hindsight 不可用(\(HindsightClient.shortReason(error))),本轮没带记忆" }
            } else {
                note = "Hindsight 地址无效,本轮没带记忆"
            }
            do {
                let user = AssistantPolicy.userPrompt(topic: topic, previous: previous,
                                                      memories: memories, transcriptWindow: window)
                let content = try await ChatClient(config: config, session: urlSession)
                    .complete(system: AssistantPolicy.systemPrompt, user: user, json: true)
                let parsed = try AssistantPolicy.parseInsight(content, memories: memories)
                guard gen == generation else { return }
                insight = parsed
                lastUpdated = now()
                memoryCount = note.isEmpty ? memories.count : nil
                status = note
            } catch {
                guard gen == generation else { return }
                status = "刷新失败:\(Self.reason(error))"
            }
            isRefreshing = false
        }
    }

    // MARK: - 写回

    private func startWriteBack(finals: [SubtitleLine]) {
        let config = store.llmConfig(sessionID: llmSessionID)
        let rows = AssistantPolicy.transcriptLines(finals, speakerNames: store.speakerNames)
        let transcript = AssistantPolicy.tail(rows, maxChars: AssistantPolicy.wrapUpChars)
        let topic = store.meetingTopic
        let latest = insight
        let date = startedAt
        var seen = Set<String>()
        let participants = finals.map { store.displayName(for: $0.speaker) }.filter { seen.insert($0).inserted }
        let documentID = "meeting:\(sessionID?.uuidString.lowercased() ?? UUID().uuidString.lowercased())"
        let tags = SubtitleStore.parseTags(store.hindsightWriteTags)
        let hindsight: HindsightClient
        do {
            hindsight = try HindsightClient(baseURL: store.hindsightURL, bank: store.hindsightBank, session: urlSession)
        } catch {
            writeBackStatus = "未写回 Hindsight:\(HindsightClient.shortReason(error))"
            return
        }
        writeBackSeq &+= 1
        let seq = writeBackSeq
        writeBackInFlight = true
        writeBackStatus = "正在整理纪要并写回 Hindsight…"

        Task { @MainActor in
            defer { if seq == writeBackSeq { writeBackInFlight = false } }
            var wrapUp: MeetingWrapUp?
            var llmNote = ""
            if config.isUsable {
                do {
                    let content = try await ChatClient(config: config, session: urlSession).complete(
                        system: AssistantPolicy.wrapUpSystemPrompt,
                        user: AssistantPolicy.wrapUpUserPrompt(topic: topic, latest: latest, transcript: transcript),
                        json: true, timeout: 90)
                    wrapUp = try AssistantPolicy.parseWrapUp(content)
                } catch {
                    llmNote = "纪要生成失败(\(Self.reason(error))),"
                }
            }
            // 大模型没成就退回会中最后一轮的总结;那也没有就不写 —— 一份空纪要进记忆库只会是噪音
            if wrapUp == nil, !latest.isEmpty {
                wrapUp = MeetingWrapUp(title: topic.isEmpty ? "会议纪要" : topic,
                                       summary: latest.summary, decisions: [], actions: latest.actions)
                llmNote += "改用会中总结,"
            }
            guard let wrapUp else {
                if seq == writeBackSeq { writeBackStatus = "\(llmNote)没有可写回的纪要" }
                return
            }
            let doc = AssistantPolicy.wrapUpDocument(wrapUp, topic: topic, date: date, participants: participants)
            let result: String
            do {
                try await hindsight.retain(content: doc, context: "LiveSubtitle 会议纪要", documentID: documentID, tags: tags)
                result = "\(llmNote)已写回 Hindsight:\(wrapUp.title)"
            } catch {
                result = "\(llmNote)写回 Hindsight 失败:\(HindsightClient.shortReason(error))"
            }
            if seq == writeBackSeq { writeBackStatus = result }
        }
    }

    // MARK: - 内部

    /// 用户会中点了「清空字幕」:旧总结是基于被丢掉的内容的,一起丢,在途的刷新也作废 ——
    /// 否则它会被当作「上一轮总结」继续喂给模型,停止时还会被写进 Hindsight。
    private func syncClear() {
        guard store.clearCount != seenClearCount else { return }
        seenClearCount = store.clearCount
        generation &+= 1
        isRefreshing = false
        insight = AssistantInsight()
        lastUpdated = nil
        memoryCount = nil
        processedFinals = store.finalsCommitted
        lastRefreshAt = now()
    }

    /// 本场的终句。按 sessionID 过滤而不是直接用 visibleLines:停止后 visibleLines 仍指本场,
    /// 但下一场 beginSession 一挪起点,写回还在后台跑时就会读到空 —— 所以 finish 里先取快照再起 Task。
    private func sessionFinals() -> [SubtitleLine] {
        guard let sid = sessionID else { return [] }
        return store.visibleLines.filter { $0.isFinal && $0.sessionID == sid }
    }

    private var missingKeyMessage: String {
        "未配置 \(store.llmProvider.displayName) key,助手不工作(设置 → 大模型)"
    }

    private static func reason(_ error: Error) -> String {
        if error is AssistantPolicy.ParseError { return "模型输出不是 JSON" }
        return ChatClient.shortReason(error)
    }
}
