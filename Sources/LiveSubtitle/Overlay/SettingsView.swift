import SwiftUI
import AppKit

/// 设置页:会议语种 + 我的声纹 + 说话人判定 + 大模型 + Hindsight + Obsidian vault 路径选择。
@MainActor
struct SettingsView: View {
    @Bindable var store: SubtitleStore
    @State private var llmTestResult = ""
    @State private var llmTesting = false
    @State private var goModels: [String] = []
    @State private var hindsightTestResult = ""
    @State private var hindsightTesting = false
    @State private var banks: [String] = []

    var body: some View {
        Form {
            Section("会议") {
                Picker("会议语种", selection: $store.meetingLanguage) {
                    ForEach(MeetingLanguage.allCases, id: \.self) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                // 运行中禁改:识别器在开始那一刻按语种构建,中途换不了。
                .disabled(store.isRunning)
                Text(store.isRunning
                     ? "字幕运行中不可切换,停止后再改。"
                     : "一个会议只有一种语言。中文会议只出原文,不做翻译。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VoiceprintSection()

            Section("说话人判定") {
                // 这根滑杆管的是【判多少句】,下面两根管的是【怎么判】—— 真机上前者才是主要矛盾:
                // 4.0s 时 18 条终句只有 4 条进了判定(P6d)。放在最上面,因为多数人要调的是它。
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("最短判定句长")
                        Spacer()
                        Text(String(format: "%.1f 秒", store.minUtteranceSeconds))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $store.minUtteranceSeconds,
                           in: SubtitleStore.minUtteranceRange,
                           step: SubtitleStore.minUtteranceStep)
                        .disabled(store.isRunning)
                }
                thresholdRow("认作「我」 θ_me", value: $store.thresholdMe)
                thresholdRow("并入同一说话人 θ_cluster", value: $store.thresholdCluster)
                Text(store.isRunning
                     ? "字幕运行中不可调整,停止后再改(判定器在开始那一刻按这三个值构建)。"
                     : """
                       短于「最短判定句长」的句子不跑声纹,沿用该轨上一句的身份。\
                       调低 = 判定覆盖更多句子,但同一个人更容易被拆成多个「说话人 N」;\
                       调高 = 更多句子靠沿用上一句,说话人换得勤时就会连着标错一串。\
                       实测(probes/RESULTS.md §P6d):不同人的余弦最高只到 0.40,\
                       够不着下面两个阈值 —— 所以调这根滑杆改变的是覆盖率,不会让别人被认成「我」。

                       θ_me 调低 = 更容易把一句话认成「我」;θ_cluster 调低 = 更容易把两个人并成一个,\
                       调高则同一个人容易被拆成多个。θ_me 始终高于 θ_cluster —— 把别人认成「我」\
                       比漏认自己更糟,所以把 θ_me 调到 θ_cluster 头上时,后者会跟着降。
                       """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            llmSection
            hindsightSection

            Section("Obsidian") {
                HStack(alignment: .firstTextBaseline) {
                    Text("Vault 路径")
                    Spacer()
                    Text(vaultDisplayPath)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(store.obsidianVaultPath)
                }
                Button("选择文件夹…") { chooseVaultFolder() }
            }
        }
        .formStyle(.grouped)
        .padding()
        .frame(width: 420)
    }

    // MARK: - 大模型

    @ViewBuilder private var llmSection: some View {
        Section("大模型(导出总结 + 会议助手)") {
            Picker("来源", selection: $store.llmProvider) {
                ForEach(LLMProvider.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            switch store.llmProvider {
            case .deepSeek:
                SecureField("DeepSeek API Key", text: $store.deepSeekAPIKey)
                    .textFieldStyle(.roundedBorder)
                TextField("模型", text: $store.deepSeekModel, prompt: Text(LLMProvider.deepSeek.defaultModel))
                    .textFieldStyle(.roundedBorder)
            case .openCodeGo:
                SecureField("OpenCode Go API Key", text: $store.openCodeGoAPIKey)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    TextField("模型", text: $store.openCodeGoModel, prompt: Text(LLMProvider.openCodeGo.defaultModel))
                        .textFieldStyle(.roundedBorder)
                    if !goModels.isEmpty {
                        Menu("选择") {
                            ForEach(goModels, id: \.self) { m in Button(m) { store.openCodeGoModel = m } }
                        }
                        .fixedSize()
                    }
                    Button("获取列表") { fetchGoModels() }.disabled(llmTesting)
                }
                Text("OpenCode Go 官方说它是给编程 agent 用的,会监控异常流量;用量大时可能被限流,可随时切回 DeepSeek。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("测试") { testLLM() }.disabled(llmTesting)
                if llmTesting { ProgressView().controlSize(.small) }
                Text(llmTestResult).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private func testLLM() {
        llmTesting = true
        llmTestResult = ""
        let config = store.llmConfig(sessionID: nil)
        Task {
            do {
                let reply = try await ChatClient(config: config).complete(
                    system: "只返回一个 JSON 对象。", user: #"返回 {"ok":true}"#, json: true, timeout: 20)
                llmTestResult = reply.contains("true") ? "可用(\(config.resolvedModel))" : "有响应但内容不对:\(reply.prefix(60))"
            } catch {
                llmTestResult = "失败:\(ChatClient.shortReason(error))"
            }
            llmTesting = false
        }
    }

    private func fetchGoModels() {
        llmTesting = true
        let config = store.llmConfig(sessionID: nil)
        Task {
            do {
                goModels = try await ChatClient(config: config).listModels().sorted()
                llmTestResult = "共 \(goModels.count) 个模型"
            } catch {
                llmTestResult = "获取失败:\(ChatClient.shortReason(error))"
            }
            llmTesting = false
        }
    }

    // MARK: - Hindsight

    @ViewBuilder private var hindsightSection: some View {
        Section("Hindsight 记忆(会议助手)") {
            TextField("地址", text: $store.hindsightURL, prompt: Text(SubtitleStore.defaultHindsightURL))
                .textFieldStyle(.roundedBorder)
            HStack {
                TextField("Bank", text: $store.hindsightBank, prompt: Text(SubtitleStore.defaultHindsightBank))
                    .textFieldStyle(.roundedBorder)
                if !banks.isEmpty {
                    Menu("选择") {
                        ForEach(banks, id: \.self) { b in Button(b) { store.hindsightBank = b } }
                    }
                    .fixedSize()
                }
            }
            TextField("检索标签(逗号分隔,空 = 不过滤)", text: $store.hindsightRecallTags)
                .textFieldStyle(.roundedBorder)
            Toggle("会后自动写回纪要", isOn: $store.hindsightWriteBack)
            TextField("写回标签", text: $store.hindsightWriteTags, prompt: Text(SubtitleStore.defaultHindsightWriteTags))
                .textFieldStyle(.roundedBorder)
                .disabled(!store.hindsightWriteBack)
            HStack {
                Button("测试连接") { testHindsight() }.disabled(hindsightTesting)
                if hindsightTesting { ProgressView().controlSize(.small) }
                Text(hindsightTestResult).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Text("每次刷新按最近字幕检索记忆;停止字幕时(本场至少 \(AssistantPolicy.minFinalsForWriteBack) 句)把纪要写进上面的 bank。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func testHindsight() {
        hindsightTesting = true
        hindsightTestResult = ""
        let url = store.hindsightURL
        let bank = store.hindsightBank
        Task {
            do {
                let client = try HindsightClient(baseURL: url, bank: bank)
                try await client.health()
                banks = try await client.listBanks()
                let b = bank.trimmingCharacters(in: .whitespacesAndNewlines)
                hindsightTestResult = banks.contains(b)
                    ? "已连接,bank 存在"
                    : "已连接;bank「\(b)」还不存在(首次写回会建)。现有:\(banks.joined(separator: "、"))"
            } catch {
                hindsightTestResult = "失败:\(HindsightClient.shortReason(error))"
            }
            hindsightTesting = false
        }
    }

    /// 一行阈值:标题 + 当前值 + 滑杆。运行中置灰 —— 与语种 Picker 同一套语义
    /// (SpeakerAttributor 在 CaptionEngine.init 那一刻按阈值构建,中途换不了)。
    @ViewBuilder private func thresholdRow(_ title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: value,
                   in: SubtitleStore.thresholdRange,
                   step: SubtitleStore.thresholdStep)
                .disabled(store.isRunning)
        }
    }

    private var vaultDisplayPath: String {
        let trimmed = store.obsidianVaultPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未选择" : trimmed
    }

    private func chooseVaultFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        panel.message = "选择 Obsidian vault 文件夹"
        if panel.runModal() == .OK, let url = panel.url {
            store.obsidianVaultPath = url.path
        }
    }
}
