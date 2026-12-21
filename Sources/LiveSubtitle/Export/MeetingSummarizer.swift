import Foundation

/// 导出用:让大模型(设置里选的 provider)对整段转录做总结,并起一个标题。
struct MeetingSummarizer {
    let client: ChatClient

    struct Result: Sendable {
        let title: String
        let summary: String
    }

    private static let systemPrompt = """
    你是中文会议纪要助手。你会阅读一段中英混合的实时字幕转录,输出简洁准确的中文纪要,\
    并为这段内容起一个不超过20字的标题。\
    你必须只返回一个 JSON 对象,格式为 {"title":"...","summary":"..."},\
    其中 summary 使用 markdown 要点(bullet points)形式,不要输出 JSON 以外的任何内容。
    """

    private struct SummaryPayload: Decodable {
        let title: String
        let summary: String
    }

    /// 传入整段转录(中英混合),返回 { title, summary }。summary 为中文纪要式总结。
    func summarize(transcript: String) async throws -> Result {
        let content = try await client.complete(system: Self.systemPrompt, user: transcript, json: true)
        guard let data = content.data(using: .utf8),
              let payload = try? JSONDecoder().decode(SummaryPayload.self, from: data) else {
            throw ChatClient.ChatError.badResponse("content JSON 解析失败: \(content)")
        }
        return Result(title: payload.title, summary: payload.summary)
    }
}
