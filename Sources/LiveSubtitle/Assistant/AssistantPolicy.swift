import Foundation

/// 助手窗显示的四块内容。
struct AssistantInsight: Sendable, Equatable {
    struct ContextItem: Sendable, Equatable {
        let text: String
        /// 来自哪条 Hindsight 记忆(简短来源标签);模型没指明或指错了就是 nil。
        let source: String?
    }

    var summary: [String] = []
    var context: [ContextItem] = []
    var suggestions: [String] = []
    var actions: [String] = []

    var isEmpty: Bool { summary.isEmpty && context.isEmpty && suggestions.isEmpty && actions.isEmpty }
}

/// 会后写回 Hindsight 的纪要。
struct MeetingWrapUp: Sendable, Equatable {
    var title: String
    var summary: [String]
    var decisions: [String]
    var actions: [String]
}

/// 会议助手的纯逻辑:什么时候刷新、喂给模型什么、怎么解析回来。不碰网络和 UI,方便单测。
enum AssistantPolicy {

    // MARK: - 刷新节奏

    /// 攒够这么多条新终句就刷新。
    static let minNewFinals = 4
    /// 有新终句、但不够 minNewFinals 时,隔这么久也刷新(说话慢的会议别一直不动)。
    static let staleInterval: TimeInterval = 30
    /// 两次刷新之间的最短间隔(自动刷新用;手动刷新不受它限)。
    static let minInterval: TimeInterval = 15
    /// 本场终句少于这个数就不写回 Hindsight(开了又马上停的那种不算会议)。
    static let minFinalsForWriteBack = 5

    /// 自动刷新判定。`sinceLast` = 距上次刷新(还没刷过就是距开场)的秒数。
    static func shouldRefresh(newFinals: Int, sinceLast: TimeInterval, inFlight: Bool) -> Bool {
        guard !inFlight, newFinals > 0, sinceLast >= minInterval else { return false }
        return newFinals >= minNewFinals || sinceLast >= staleInterval
    }

    // MARK: - 输入拼接

    /// 每次刷新带给模型的最近转录长度上限(字符)。更早的内容靠上一次的滚动总结带着走。
    static let windowChars = 3000
    /// 会后收尾那一次的转录上限。超了只留尾部,前面靠滚动总结。
    static let wrapUpChars = 24000
    /// recall query 长度上限。query 是拿来做检索的,太长反而稀释。
    static let queryChars = 400

    /// 终句 → 一行文本:「说话人:原文(译:译文)」。只收终句,中间态还在变。
    static func transcriptLines(_ lines: some Sequence<SubtitleLine>,
                                speakerNames: [SpeakerID.Kind: String]) -> [String] {
        lines.filter(\.isFinal).map { line in
            let speaker = line.speaker.displayName(overrides: speakerNames)
            var row = "\(speaker):\(line.original)"
            if let zh = line.translated?.trimmingCharacters(in: .whitespacesAndNewlines),
               !zh.isEmpty, !line.translationProvisional {
                row += "(译:\(zh))"
            }
            return row
        }
    }

    /// 从尾部往前取,总长不超过 maxChars;一行本身就超长时截它的尾部。
    static func tail(_ rows: [String], maxChars: Int) -> String {
        var picked: [String] = []
        var total = 0
        for row in rows.reversed() {
            let cost = row.count + (picked.isEmpty ? 0 : 1)
            if total + cost > maxChars {
                if picked.isEmpty { picked.append(String(row.suffix(maxChars))) }
                break
            }
            picked.append(row)
            total += cost
        }
        return picked.reversed().joined(separator: "\n")
    }

    /// recall 用的检索语句:议题 + 最近几句原文。说话人前缀和译文去掉,只留内容。
    static func recallQuery(topic: String, recentOriginals: [String]) -> String {
        let topic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        let budget = max(0, queryChars - topic.count - 1)
        let recent = tail(recentOriginals, maxChars: budget).replacingOccurrences(of: "\n", with: " ")
        return [topic, recent].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// 记忆的简短来源标签,给助手窗「相关背景」后面标出处。
    static func sourceLabel(_ m: HindsightClient.Memory) -> String {
        if let doc = m.documentID, !doc.isEmpty {
            // 文件类 document_id 形如 file:/Users/…/README.md,只留文件名
            if doc.hasPrefix("file:") { return (doc as NSString).lastPathComponent }
            // 会话/会议类的 id 后半截是 uuid,给人看没意义,换成类别
            if doc.hasPrefix("meeting:") { return "过往会议" }
            if ["conversation:", "claude-session:", "session:"].contains(where: doc.hasPrefix) { return "过往对话" }
            return doc.count > 40 ? String(doc.prefix(40)) + "…" : doc
        }
        if let ctx = m.context, !ctx.isEmpty { return ctx.count > 40 ? String(ctx.prefix(40)) + "…" : ctx }
        return m.type ?? "记忆"
    }

    // MARK: - 提示词

    static let systemPrompt = """
    你是会议中的实时助手,读者是正在开会的「我」。你会拿到:本场议题(可能为空)、上一轮的总结和待办、\
    从我的个人记忆库检索到的若干条记忆(编号 M1、M2…,可能和本场无关)、最近一段实时字幕\
    (语音识别结果,可能有错字;英文句子后面括号里是机器翻译)。
    用中文输出,只返回一个 JSON 对象,不要输出其他任何内容:
    {"summary":["..."],"context":[{"text":"...","ref":1}],"suggestions":["..."],"actions":["..."]}
    - summary:本场到目前为止会上说了什么,3–6 条,每条一句。只写字幕里的内容,记忆里的事放 context,不要写进 summary。\
    在上一轮总结的基础上更新,不要只总结最近这一段。
    - context:记忆里和当前话题真正相关的背景(过去的决定、事实、约束),每条说明它和当前话题的关系,\
    ref 填对应记忆的编号数字。不相关的记忆不要硬凑,没有就给空数组。最多 4 条。
    - suggestions:我现在可以追问的问题、该指出的风险或分歧、可以补充的信息,最多 4 条,具体、可直接说出口。
    - actions:到目前为止会上定下的决定和待办(谁做什么),保留上一轮仍然成立的,没有就给空数组。
    不要编造字幕和记忆里都没有的事实。
    """

    static func userPrompt(topic: String, previous: AssistantInsight?,
                           memories: [HindsightClient.Memory], transcriptWindow: String) -> String {
        var parts: [String] = []
        let t = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        parts.append("# 本场议题\n" + (t.isEmpty ? "(未填)" : t))
        if let p = previous, !p.isEmpty {
            parts.append("# 上一轮总结\n" + bullets(p.summary))
            parts.append("# 上一轮决定和待办\n" + bullets(p.actions))
        }
        if memories.isEmpty {
            parts.append("# 记忆\n(没有检索到)")
        } else {
            let rows = memories.enumerated().map { i, m in "M\(i + 1). \(m.text)" }
            parts.append("# 记忆\n" + rows.joined(separator: "\n"))
        }
        parts.append("# 最近字幕\n" + (transcriptWindow.isEmpty ? "(暂无)" : transcriptWindow))
        return parts.joined(separator: "\n\n")
    }

    static let wrapUpSystemPrompt = """
    你是会议纪要助手。会议已经结束,你会拿到本场议题、会中的滚动总结和决定、以及会议字幕\
    (语音识别结果,可能有错字;英文句子后面括号里是机器翻译;字幕太长时只给了后半段)。
    用中文输出一份写进个人记忆库的纪要,只返回一个 JSON 对象,不要输出其他任何内容:
    {"title":"不超过20字","summary":["..."],"decisions":["..."],"actions":["..."]}
    - summary:讨论了什么、各方观点和结论,5–10 条,写成脱离上下文也能看懂的完整句子(写清人名、系统名、数字)。
    - decisions:定下来的决定;actions:待办,写清谁做什么、什么时候。没有就给空数组。
    不要编造字幕里没有的事实。
    """

    static func wrapUpUserPrompt(topic: String, latest: AssistantInsight?, transcript: String) -> String {
        var parts: [String] = []
        let t = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        parts.append("# 本场议题\n" + (t.isEmpty ? "(未填)" : t))
        if let l = latest, !l.isEmpty {
            parts.append("# 会中滚动总结\n" + bullets(l.summary))
            parts.append("# 会中记下的决定和待办\n" + bullets(l.actions))
        }
        parts.append("# 字幕\n" + transcript)
        return parts.joined(separator: "\n\n")
    }

    private static func bullets(_ items: [String]) -> String {
        items.isEmpty ? "(无)" : items.map { "- \($0)" }.joined(separator: "\n")
    }

    // MARK: - 解析

    enum ParseError: Error, Equatable { case notJSON(String) }

    /// 解析模型输出。字段缺失按空处理,类型不对的条目丢掉 —— 模型偶尔少给一块,不该让整轮作废。
    /// 只有根本不是 JSON 对象时才报错。
    static func parseInsight(_ content: String, memories: [HindsightClient.Memory]) throws -> AssistantInsight {
        let obj = try jsonObject(content)
        var insight = AssistantInsight()
        insight.summary = strings(obj["summary"])
        insight.suggestions = strings(obj["suggestions"])
        insight.actions = strings(obj["actions"])
        if let items = obj["context"] as? [Any] {
            insight.context = items.compactMap { item -> AssistantInsight.ContextItem? in
                if let s = item as? String { return clean(s).map { .init(text: $0, source: nil) } }
                guard let d = item as? [String: Any], let text = clean(d["text"] as? String) else { return nil }
                let ref = (d["ref"] as? Int) ?? Int(String(describing: d["ref"] ?? "").filter(\.isNumber))
                // 不用 1...count 区间:没有记忆时 count = 0,`1...0` 会直接崩
                let source = ref.flatMap { $0 >= 1 && $0 <= memories.count ? sourceLabel(memories[$0 - 1]) : nil }
                return .init(text: text, source: source)
            }
        }
        return insight
    }

    static func parseWrapUp(_ content: String) throws -> MeetingWrapUp {
        let obj = try jsonObject(content)
        return MeetingWrapUp(title: clean(obj["title"] as? String) ?? "会议纪要",
                             summary: strings(obj["summary"]),
                             decisions: strings(obj["decisions"]),
                             actions: strings(obj["actions"]))
    }

    /// 写进 Hindsight 的正文。`date` 写绝对时间,Hindsight 抽事实时能挂上时间。
    static func wrapUpDocument(_ w: MeetingWrapUp, topic: String, date: Date, participants: [String]) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm ZZZZZ"
        var parts = ["# 会议纪要:\(w.title)", "时间:\(f.string(from: date))"]
        let t = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { parts.append("议题:\(t)") }
        if !participants.isEmpty { parts.append("发言人(字幕里的标签):\(participants.joined(separator: "、"))") }
        parts.append("## 要点\n" + bullets(w.summary))
        if !w.decisions.isEmpty { parts.append("## 决定\n" + bullets(w.decisions)) }
        if !w.actions.isEmpty { parts.append("## 待办\n" + bullets(w.actions)) }
        return parts.joined(separator: "\n\n")
    }

    // MARK: - 内部

    /// 取出 JSON 对象。容忍模型把 JSON 包在 ```json 代码块里。
    private static func jsonObject(_ content: String) throws -> [String: Any] {
        var s = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = s.firstIndex(of: "{"), let end = s.lastIndex(of: "}"), start < end {
            s = String(s[start...end])
        }
        guard let data = s.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ParseError.notJSON(String(content.prefix(200)))
        }
        return obj
    }

    private static func strings(_ value: Any?) -> [String] {
        if let s = value as? String { return clean(s).map { [$0] } ?? [] }
        return (value as? [Any])?.compactMap { clean($0 as? String) } ?? []
    }

    private static func clean(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}
