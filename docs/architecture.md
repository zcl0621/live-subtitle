# 架构与设计决策

LiveSubtitle 是 macOS 上的本地实时会议字幕。两条音频轨（系统音 = 对方，麦克风 = 我）各自做流式识别，英文会议再翻成中文，显示在置顶浮窗里。说话人识别单独写在 [speaker-attribution.md](speaker-attribution.md)。

本文描述的是 2026-12-11 `main` 上代码的实际行为。探针的原始数据在 `probes/RESULTS.md`，这里只留结论。

## 数据流

```
SystemAudioSource (ScreenCaptureKit, 48k/2ch/Float32) ─┐
MicSource (AVAudioEngine 裸采集, 取 0 声道)            ─┤  FormatConverter → 16k / Int16 / 单声道
                                                        ▼  AsyncStream(.bufferingNewest(32)),每轨一个 Task
                          TranscriptionPipeline (actor, 每轨一个 SpeechAnalyzer + SpeechTranscriber)
                                │  同一批样本写进 60s 环形缓冲(声纹切片用)
                                ▼  TranscriptEvent: 中间态 / 终句(终句带 audioRange)
                          CaptionEngine (@MainActor, 编排)
                     ┌──────────┼───────────────────────────┐
                     ▼          ▼                           ▼
        SubtitleStore      TranslationService (每轨一个)   SpeakerAttributor (声纹)
        (@Observable)      英→中,仅英文会议               终句身份回填
                     │
                     ▼
        OverlayController: 字幕条 / 小窗 两种 NSPanel
```

## 模块

| 目录 | 内容 |
|---|---|
| `Audio/` | `AudioSource` 协议；`SystemAudioSource`（ScreenCaptureKit，只要音频，`excludesCurrentProcessAudio = true`）；`MicSource`；`FormatConverter`（`AVAudioConverter` 转到 16k/Int16/单声道，每个 buffer 前 `reset()`，否则只有第一个 buffer 出声） |
| `Speech/` | `TranscriptionPipeline`：`SpeechTranscriber(locale:)`，`reportingOptions [.volatileResults, .fastResults]`，`attributeOptions [.audioTimeRange]`；`ensureModel()` 用 `AssetInventory` 按需下载识别模型 |
| `Translation/` | `TranslationService`：`TranslationSession(installedSource: en, target: zh-Hans)`，调用串行排队；`TranslationRetryGate` 管重建退避 |
| `Pipeline/` | `CaptionEngine`：开停、每轨的喂数据 / 消费循环、翻译与声纹归属的触发 |
| `Models/` | `Track` / `SpeakerID` / `SubtitleLine` / `MeetingLanguage` 等值类型；`SubtitleStore`（字幕行状态机 + 全部设置） |
| `Overlay/` | `OverlayController`、`SubtitleBarView`、`MiniWindowView`、`SettingsView`、`VoiceprintSection`、`PermissionsManager` |
| `Voiceprint/` | 声纹归属，见 [speaker-attribution.md](speaker-attribution.md) |
| `Export/` | `ObsidianExporter`、`DeepSeekClient`、`ExportCoordinator` |
| `scripts/` | `build-app.sh` 打 `.app` 并签名；`make-icon.swift` 画应用图标 |
| `probes/` | 立项和各阶段前跑的可行性探针，独立编译，不进主包 |

## 关键行为

**识别与上屏**
- 中间态先进 `pendingVolatile` 暂存，每 120ms 统一刷到屏上，防止两轨高频更新引起闪烁。终句不节流，立即上屏，并在原位把该轨的灰字行升级为定稿（同一个 id）。
- `SubtitleStore.lines` 在多次开停之间不清空，每次开始换一个 `sessionID`，导出按它切出“最后一场”。最多保留 2000 行，超出丢最旧的。屏上只显示本场：`beginSession` 记下本场起点，字幕条和小窗都读 `visibleLines`，上一场的行留在内存里只供导出。控制面板「清空字幕」（`clearAll`，要二次确认）才会连历史一起丢掉，清完就没有可导出的内容。

**翻译**
- 只有英文会议翻译。中文会议整条翻译链路不启动（不暖机、不起边说边译循环），显示模式实际退化为只显示原文。
- 终句：显示模式含译文时，终句定稿后送翻译，结果按行 id 回填。
- 边说边译（控制面板开关，默认开）：每 450ms 把各轨当前中间态送翻译，内容没变或上一次还没回来就跳过。这时的译文标记为临时（`translationProvisional`）；终句的成句译文到了就覆盖，终句翻译失败时不把半句译文当定稿，回退显示原文。
- 翻译失败：先丢掉旧 session、重建一次再试；重建也失败就 30 秒内不再重建。行被标为 `translationFailed`，界面显示原文，不会一直停在“翻译中…”。这是 2026-08-15 修的：之前一次失效后整场都翻不出来，只能去系统设置重新下载语言包。重建也失败时 `TranslationService` 置 `needsLanguagePackReinstall`，`CaptionEngine` 在定稿句翻译失败时读取它，控制面板提示去系统设置删掉并重新下载中文语言包，每场最多提示一次。
- 暖机失败（多半是没装中文语言包）时，控制面板提示一次去系统设置安装；每条轨都会各自尝试暖机。

**浮窗**
- 字幕条（bar）：显示最近 3 行，默认点击穿透；打开“布局编辑”后才可拖动，位置存 `ls.barX/Y`，宽度 600–1400 可调。
- 小窗（mini）：本场历史，可滚动、可拖动、可缩放，位置和尺寸存 `ls.miniX/Y/W/H`。里面可以点说话人标签改名，所以面板是 `KeyablePanel`（能拿键盘焦点）。
- Pin：开启时面板层级为 `.screenSaver`，关闭时为 `.floating`。
- 设置（显示模式、形态、透明度、字号、Pin、会议语种、声纹参数、DeepSeek key、vault 路径等）都存 `UserDefaults`，键名前缀 `ls.`。

**开停与权限**
- 点“开始字幕”时才请求麦克风和屏幕录制权限（`PermissionsManager.requestAll()`），启动 app 时不请求。设置页录声纹只请求麦克风。
- 停止：先并发停所有采集源，再并发对各 pipeline 做 `finalizeAndFinishThroughEndOfInput()`。
- 单轨失败只上报该轨的错误，另一轨照常跑；翻译和声纹失败都不影响原文字幕。

**导出到 Obsidian**（控制面板按钮，手动触发）
- 只取最后一场的终句。写到 `<vault>/<yyyy-MM-dd>-<标题>.md`，同名时加 `-2`、`-3`；vault 目录不存在就报错。内容是 frontmatter（title/date/tags/source）、`## 总结`、`## 转录`，转录每行是 `- **说话人**:原文 — 译文`。
- 填了 DeepSeek key 时，把转录发到 `api.deepseek.com/chat/completions`（`deepseek-chat`，JSON 输出），拿回标题和总结；没 key 或调用失败就用默认标题和占位总结，照样写文件。

## 设计决策与依据

**实时链路全部本地，只有导出可以上云。** 识别用 Apple `SpeechAnalyzer`，翻译用 Apple `TranslationSession`，都离线。立项时定的底线是：本地方案过不了关就暂停项目，不改用云端识别或翻译。上云的只有用户主动点导出时的 DeepSeek 总结。另外有三处首次使用需要联网下载：识别模型、翻译语言包、声纹模型。

**本地方案可行性（2026-07-07 探针 P1/P1b/P2/P5a）**
- 识别：真人美音、英音朗读（8kHz 电话音质）WER 约 2–4%。印度口音等更重的口音没测过。
- 识别模型可以在后台程序里自己下载（`AssetInventory`）。翻译语言包不行（`canRequestDownloads = false`），必须用户在系统设置里装一次。
- 翻译：暖机后单句 40–130ms，首句约 0.84s；15 句里约 80% 读得懂，习语会翻错（例如 “you're breaking up” 译成“你要分手了”）。
- 两个 `SpeechAnalyzer` 同时跑是真并行，互不干扰，所以双轨各用一个 analyzer。
- analyzer 的输入格式是 16k / Int16 / 单声道。系统音是 48k/2ch/Float32，所以 `FormatConverter` 是必需的。

**开 `.fastResults`。** 实测终句滞后中位数从 3.12s 降到 1.70s（最大 4.72s → 2.18s），中间态首次出现约 0.1s。所以现在的体感是：英文原文几乎实时，中文译文晚约 2 秒。立项时“端到端 1 秒内出译文”的目标达不到，已放弃。

**不靠“中间态稳定后提前翻译”来省延迟。** P1c 测过：终句前的那段时间主要花在中间态逐步变对，而不是文本已经对了在等确认，提前翻省下的时间不稳定。现在的边说边译只是让译文早点出现，结果是临时的，以终句译文为准。

**系统音用 ScreenCaptureKit，不用 Core Audio Process Tap。** P3 实测纯音频采集可用（48k/2ch/Float32），排除自身进程声音也生效。代价是需要“屏幕录制”授权。

**麦克风不开 VoiceProcessing（回声消除）。** 2026-07-09 真机实测加社区项目的经验，VP 对这套双轨方案只有坏处：输入变成多声道（7 或 9 路，数量还会变），整体下混后是静音；扬声器音量被压低；ScreenCaptureKit 采到的系统音变得接近静音；而且消不掉别的 app 从扬声器放出来的对方声音。现在是裸采集，只取 0 声道。

**界面是普通窗口 app，不是菜单栏 app。** 2026-07-30 改的。原来用 `MenuBarExtra`，从访达启动时菜单栏图标始终不出现：状态项已注册、app 正常运行、没有任何报错。用最小测试 app 二分过（样式、`Settings` 场景、delegate adaptor、权限请求组合、全新 bundle id），根因没查到，于是改成 `WindowGroup` 控制面板加 `Settings` 场景。曾怀疑是“启动时同时请求两项权限”造成的，后来去掉权限请求也复现，这个怀疑不成立。权限仍在点“开始字幕”时请求，理由是 macOS 用到才问的惯例，不是这个已证伪的判断。

**构建用 SwiftPM 加打包脚本，不用 `.xcodeproj`。** 单一可执行 target，测试用 `@testable import`。要拿 TCC 授权必须是 `.app`，由 `scripts/build-app.sh` 生成 Info.plist 并签名。

**用固定的自签名证书签名。** ad-hoc 签名的 designated requirement 就是二进制的 CDHash，每次重打包都会变，TCC 就当成新程序：权限框反复弹，还出现过 `authorizationStatus` 显示已授权、麦克风却采不到数据的情况。脚本会优先用名为 `LiveSubtitle Dev` 的代码签名证书（可用 `LS_SIGN_ID` 改名），找不到才退回 ad-hoc。证书的做法写在脚本注释里。

**DeepSeek API key 明文存 `UserDefaults`。** 自用可以接受。如果以后上架或开沙盒，要改存 Keychain；vault 路径也要改成 security-scoped bookmark。

## 已知限制

- **外放漏音**：不戴耳机时，对方的声音会被麦克风收进去，同一句话在两条轨上各识别一次、上屏两遍。声纹能把漏进来的那句标成对方而不是“我”，但只对够长的终句有效，中间态和短句仍显示为“我”。目前的解决办法是戴耳机。要在软件里解决得做跨轨去重，没有排期。
- **翻译没有上下文**：逐句翻，代词和专有名词前后可能不一致。要解决得上云端大模型，和“实时链路全本地”冲突，不做。
- 延迟没有继续调：`SpeechAnalyzer.finalize(through:)` 强制提前定稿没试过，真实连续对话下的终句滞后分布、边说边译开关前后的差异也没量过。
- 没处理音频路由变化（通话中途插拔耳机、切输出设备）。
- 拔外接显示器时，已显示的浮窗不会自动挪回来；下次创建时会夹回屏内。
- 识别器语种在开始时固定。会议语种选错（比如英文识别器听日语），输出会是乱码。
- 只保留 2000 行，极长的会话会丢最早的部分，导出也只能导出还在的行。

## 测试覆盖

`swift test` 只覆盖不依赖硬件和授权的逻辑：字幕状态机、设置持久化与阈值约束、格式转换、环形缓冲、聚类、声纹档案读写、导出格式、翻译重试闸门、引擎的部分编排。音频采集、识别、翻译效果、授权流程、浮窗交互要真机手测。Phase 3–5 的交互（三种显示模式、字幕条与小窗、Pin、外观调节、布局编辑、设置页、导出）在 2026-07-30 由用户真机验收过。
