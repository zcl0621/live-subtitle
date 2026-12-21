# LiveSubtitle

macOS 上的本地实时会议字幕，个人自用。同时听系统音频（对方）和麦克风（我），用 Apple 本地的语音识别出原文，英文会议再用本地翻译出中文，字幕显示在置顶浮窗里，说话人按声纹区分。会后可以一键导出到 Obsidian，填了 DeepSeek API key 的话会附上总结和标题。

开了「会议助手」的话，另一个浮窗会结合本机 Hindsight 记忆实时给出总结、相关背景、建议和待办，会后把纪要写回 Hindsight。大模型可选 DeepSeek 或 OpenCode Go。

实时字幕不联网。联网的只有：首次下载识别模型和声纹模型、导出时调用大模型（可不用）、会议助手（默认关）。

## 环境

- macOS 26 或更新，带 macOS 26 SDK 的 Swift 6 工具链。目前只在 Apple silicon 上跑过。
- 英文会议要翻译，先在 系统设置 → 通用 → 语言与地区 → 翻译语言 里装“中文（简体）”。app 没法自己下载这个包。

## 构建和运行

```bash
bash scripts/build-app.sh            # 默认 debug；release 用 bash scripts/build-app.sh release
open build/LiveSubtitle.app
```

麦克风和屏幕录制授权要求以 `.app` 运行，所以用脚本打包，不直接 `swift run`。

签名：钥匙串里有名为 `LiveSubtitle Dev` 的代码签名证书时脚本会用它（可用 `LS_SIGN_ID` 指定别的名字），否则退回 ad-hoc 签名。ad-hoc 签名每次重新打包都会让系统授权失效、重新弹权限框。造证书的步骤写在 `scripts/build-app.sh` 的注释里。

使用：
- 点“开始字幕”时系统会请求麦克风和屏幕录制权限（采系统声音需要屏幕录制授权）。
- 设置（⌘,）里选会议语种、录自己的声纹（中英各一份，每份至少 15 秒）、选大模型并填 key、填 Hindsight 地址和 bank、选 Obsidian vault 目录。
- 会议助手：控制面板勾上「会议助手」，可填本场议题，开始字幕后会多出一个助手窗。

## 测试

```bash
swift test
```

只覆盖不依赖硬件和授权的逻辑，采集、识别、翻译和界面要真机试。对真 Hindsight 和大模型的冒烟测试：`LS_LIVE_TESTS=1 swift test --filter LiveIntegrationTests`。

## 文档

- [docs/architecture.md](docs/architecture.md)：模块、数据流、设计决策和依据、已知限制
- [docs/speaker-attribution.md](docs/speaker-attribution.md)：声纹说话人识别的流程、参数和标定依据、验收状态
- `probes/`：立项和各阶段的可行性探针代码，原始结果在 `probes/RESULTS.md`
