import SwiftUI

/// 助手窗:滚动总结 / 相关背景 / 建议 / 决定和待办。外观跟小窗一致(深色圆角、跟随透明度)。
struct AssistantView: View {
    var store: SubtitleStore
    var assistant: MeetingAssistant

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(.white.opacity(0.12))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if assistant.insight.isEmpty {
                        Text(emptyHint)
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.55))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        section("总结", items: assistant.insight.summary)
                        contextSection
                        section("建议", items: assistant.insight.suggestions)
                        section("决定和待办", items: assistant.insight.actions)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
        }
        .frame(minWidth: 280, maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
        .background(.black.opacity(store.opacity), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.12)))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("会议助手").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            if assistant.isRefreshing {
                ProgressView().controlSize(.mini)
            }
            Text(headerStatus)
                .font(.system(size: 11))
                .foregroundStyle(assistant.status.isEmpty ? .white.opacity(0.5) : .orange)
                .lineLimit(2)
                .help(assistant.status)
            Spacer(minLength: 4)
            Button("刷新") { assistant.refreshNow() }
                .controlSize(.small)
                .disabled(!assistant.isActive || assistant.isRefreshing)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var headerStatus: String {
        if !assistant.status.isEmpty { return assistant.status }
        guard let t = assistant.lastUpdated else { return assistant.isActive ? "等字幕…" : "已停止" }
        let time = t.formatted(date: .omitted, time: .standard)
        if let n = assistant.memoryCount { return "更新于 \(time) · 记忆 \(n) 条" }
        return "更新于 \(time)"
    }

    private var emptyHint: String {
        assistant.isActive
            ? "攒够几句字幕后自动刷新(也可以点「刷新」)。在控制面板填「本场议题」,检索记忆会更准。"
            : "会议助手没有在运行。"
    }

    @ViewBuilder private func section(_ title: String, items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle(title)
            if items.isEmpty {
                Text("(暂无)").font(.system(size: 12)).foregroundStyle(.white.opacity(0.4))
            } else {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    bullet(item)
                }
            }
        }
    }

    @ViewBuilder private var contextSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle("相关背景")
            if assistant.insight.context.isEmpty {
                Text("(记忆里没找到相关的)").font(.system(size: 12)).foregroundStyle(.white.opacity(0.4))
            } else {
                ForEach(Array(assistant.insight.context.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 2) {
                        bullet(item.text)
                        if let source = item.source {
                            Text("来源:\(source)")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.4))
                                .padding(.leading, 14)
                        }
                    }
                }
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("•").foregroundStyle(.white.opacity(0.5))
            Text(text).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 13))
    }
}
