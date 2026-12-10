# LiveSubtitle

macOS 26+ 本地实时会议字幕 app，Swift 6 / SwiftPM，单个可执行 target `LiveSubtitle`。架构和设计决策见 `docs/architecture.md`，声纹说话人识别见 `docs/speaker-attribution.md`。

## 命令

- 构建：`swift build`
- 测试：`swift test`（只覆盖纯逻辑；采集、识别、翻译、授权要打包后真机试）
- 打包运行：`bash scripts/build-app.sh && open build/LiveSubtitle.app`
- `probes/` 是独立编译的探针，不在主包里。

## 文档

- 固实文档放 docs/，一个主题一份，有变化就改原文件，不新建 v2/final/new。README 只讲这是什么、怎么跑。
- 过程文档（计划、排查记录、交接）只放 docs/plans/；任务结束时把结论并进固实文档，然后删掉过程文档。
- 写结论和依据，不写过程流水账。涉及时间的写绝对日期。
- 文档和代码对不上时以代码为准，顺手把文档改对。
